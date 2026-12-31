#!/usr/bin/perl
# LamBoot Proxmox Hookscript
# version: 0.8.5
#
# Refreshes the per-VM configuration JSON at pre-start and captures boot
# health at post-stop. Reads /etc/lamboot/fleet.toml (schema v1) to
# determine fleet ID and per-VM role, and emits the shared per-VM JSON
# schema v1 (matching what lamboot-pve-setup writes at setup time) to
# /var/lib/lamboot/<VMID>.json.
#
# This file is configured permanently on each VM by lamboot-pve-setup via
# a single `args:` line containing
#     -fw_cfg name=opt/lamboot/config,file=/var/lib/lamboot/<VMID>.json
# The hookscript therefore does NOT call `qm set` at any lifecycle event —
# the args line is set once, at setup time, on a stopped VM. QEMU then
# exposes the JSON file via fw_cfg on every boot; the hookscript's only
# job here is to refresh the file's contents so the guest sees current
# fleet metadata.
#
# Prior behavior (pre-0.8.4) mutated VM config via `qm set --args` during
# pre-start, which silently failed because Proxmox config-locks the VM
# configuration during that lifecycle phase.
#
# Failure policy: this hook never blocks a VM from starting or stopping. Every
# phase traps its own errors, writes one line to the system log (logger) and
# to /var/log/lamboot/hookscript.log when it can, prints nothing, and exits 0.
#
# Install:
#   cp lamboot-hookscript.pl /var/lib/vz/snippets/
#   chmod +x /var/lib/vz/snippets/lamboot-hookscript.pl
#   # Then `sudo lamboot-pve-setup setup <VMID>` on each VM (from the
#   # lamboot-toolkit-pve package) to attach this hookscript + the
#   # permanent args: line + write initial per-VM JSON.
#
# Requires: lamboot-pve-monitor installed at /usr/bin/ or /usr/local/bin/ (for post-stop
# boot-health capture). Python 3 with either tomllib (stdlib in 3.11+) or
# tomli (fallback) for fleet.toml parsing. Perl core modules only (POSIX,
# Fcntl, JSON::PP).

use strict;
use warnings;
use POSIX ();
use Fcntl qw(O_RDONLY O_WRONLY O_CREAT O_EXCL O_APPEND O_NOFOLLOW S_ISDIR S_ISREG);

my $HOOKSCRIPT_VERSION = '0.8.5';

# The tests move every path under a scratch root. The override is honored
# only when this process is not root: a root hook that obeyed an environment
# variable would let whoever sets the variable redirect where root reads
# configuration and runs helpers from.
my $TEST_ROOT = '';
if ($> != 0 && $< != 0 && defined $ENV{LAMBOOT_HOOK_TEST_ROOT}
    && length $ENV{LAMBOOT_HOOK_TEST_ROOT}) {
    $TEST_ROOT = $ENV{LAMBOOT_HOOK_TEST_ROOT};
}

# Helpers are looked up here and nowhere else, so a PATH inherited from the
# caller (or a planted ~/bin) never decides which python3 runs as root.
my @SYSTEM_PATH = $TEST_ROOT ? ("$TEST_ROOT/bin") : qw(/usr/sbin /usr/bin /sbin /bin);

# lamboot-pve-monitor is the installed name (the units run /usr/bin/lamboot-pve-monitor);
# lamboot-monitor.py is the old one, kept so a node that still has only it works.
my ($MONITOR) = grep { -e } map { "$TEST_ROOT$_" }
    qw(/usr/bin/lamboot-pve-monitor /usr/local/bin/lamboot-pve-monitor /usr/local/bin/lamboot-monitor.py);
$MONITOR //= "$TEST_ROOT/usr/bin/lamboot-pve-monitor";
my $LOG_DIR        = "$TEST_ROOT/var/log/lamboot";
my $FLEET_LOG      = "$LOG_DIR/fleet.jsonl";
my $HOOKSCRIPT_LOG = "$LOG_DIR/hookscript.log";
my $FLEET_TOML     = "$TEST_ROOT/etc/lamboot/fleet.toml";
my $STATE_DIR      = "$TEST_ROOT/var/lib/lamboot";
my $CONF_DIR       = "$TEST_ROOT/etc/pve/qemu-server";
my $SCHEMA_VERSION = 'v1';

# Seconds. A hung helper must cost a VM start a few seconds, not the start.
my %TIMEOUT = (python => 10, monitor => 15, logger => 5);
my $HOOK_DEADLINE = 45;
if ($TEST_ROOT && ($ENV{LAMBOOT_HOOK_TEST_TIMEOUT} // '') =~ /\A[1-9][0-9]?\z/) {
    $TIMEOUT{$_} = $ENV{LAMBOOT_HOOK_TEST_TIMEOUT} for keys %TIMEOUT;
    $HOOK_DEADLINE = 6 * $ENV{LAMBOOT_HOOK_TEST_TIMEOUT} + 4;
}

my $MAX_CONF_LINES   = 5000;
my $MAX_CONF_LINE    = 16384;
my $MAX_LOG_FIELD    = 400;
my $MAX_TOML_BYTES   = 1_048_576;
my $VMID_PATTERN     = qr/\A[1-9][0-9]{0,8}\z/;

# TOML has no parser in core Perl, so Python's tomllib reads fleet.toml. The
# program travels in argv (`-I -c`) instead of a file: a script file puts its
# directory first on Python's module path, and any directory a local user can
# write to would let them substitute json or tomllib and run as root. `-I`
# drops the script directory, the current directory, PYTHONPATH and the user
# site. tomli is the fallback on Pythons older than 3.11.
my $TOML_PROGRAM = <<'PY';
import json, sys
try:
    import tomllib
except ImportError:
    try:
        import tomli as tomllib
    except ImportError:
        print(json.dumps({'error': 'no TOML parser (Python 3.11 or python3-tomli)'}))
        sys.exit(0)
try:
    with open(sys.argv[1], 'rb') as f:
        data = tomllib.load(f)
except Exception as e:
    print(json.dumps({'error': 'cannot parse fleet.toml (' + type(e).__name__ + ')'}))
    sys.exit(0)
if data.get('schema_version') not in (None, 1):
    print(json.dumps({'error': 'fleet.toml schema_version is not 1'}))
    sys.exit(0)
print(json.dumps({'data': data}, default=str))
PY

my $child_pid;
my $syslog_works = 1;
my $own_log_failed = 0;
my $log_dir_error;

# A failure here (a warning, a closed pipe, a full disk) must never reach
# Proxmox as output or as a signal death; the run's outcome is the log line.
$SIG{__WARN__} = sub { };
$SIG{PIPE}     = 'IGNORE';
$SIG{XFSZ}     = 'IGNORE';
$SIG{ALRM}     = sub {
    $SIG{ALRM} = 'IGNORE';
    kill 'KILL', -$child_pid if $child_pid;
    append_line($HOOKSCRIPT_LOG, stamped(log_text('-', '-', "FAILED: the hook ran past $HOOK_DEADLINE seconds and gave up (the VM start or stop is not affected)")));
    POSIX::_exit(0);
};

# Exit status 0 whatever happened above, including an uncaught die.
END { $? = 0 }

umask 077;
chdir '/';
alarm $HOOK_DEADLINE;

eval { dispatch_phase(@ARGV); 1 } or report_failure('-', '-', "unexpected error: " . ($@ // 'unknown'));
exit 0;

# ----------------------------------------------------------------------
# Lifecycle handlers
# ----------------------------------------------------------------------

sub dispatch_phase {
    my ($vmid, $phase, @rest) = @_;

    $log_dir_error = ensure_trusted_dir($LOG_DIR);

    unless (defined $vmid && defined $phase && !@rest
        && $vmid =~ $VMID_PATTERN
        && $phase =~ /\A(?:pre-start|post-start|pre-stop|post-stop)\z/) {
        my $shown = join(' ', map { defined $_ ? "'" . strip_controls($_, 40) . "'" : 'none' } @_[0, 1]);
        report_failure('-', '-', "refusing arguments (want <vmid> <phase>): $shown"
            . (@rest ? ' and ' . scalar(@rest) . ' more' : ''));
        return;
    }

    if (defined $log_dir_error) {
        report_failure($vmid, $phase, "log directory unusable: $log_dir_error");
    }

    trap_errors($vmid, $phase, 'unexpected error', sub {
        if    ($phase eq 'pre-start')  { handle_pre_start($vmid) }
        elsif ($phase eq 'post-start') { handle_post_start($vmid) }
        elsif ($phase eq 'post-stop')  { handle_post_stop($vmid) }
        # pre-stop: nothing to do; the phase exists so Proxmox may call it.
    });
}

# Runs CODE; an error becomes one failure line instead of a non-zero exit.
sub trap_errors {
    my ($vmid, $phase, $what, $code) = @_;
    return 1 if eval { $code->(); 1 };
    my $err = defined $@ && length "$@" ? "$@" : 'unknown error';
    report_failure($vmid, $phase, "$what: $err");
    return 0;
}

sub handle_pre_start {
    my ($vmid) = @_;
    log_event($vmid, 'pre-start', 'VM starting');

    # Refresh the per-VM JSON exposed via fw_cfg. This is the primary
    # work the new hookscript does — replaces the old SMBIOS-via-qm-set
    # trick that deadlocked on config lock.
    my $fleet = {};
    trap_errors($vmid, 'pre-start', 'reading fleet.toml', sub { $fleet = load_fleet_config($FLEET_TOML) });
    my $hooks = ref $fleet->{hookscript} eq 'HASH' ? $fleet->{hookscript} : {};

    my %vm_meta = (name => '', tags => []);
    trap_errors($vmid, 'pre-start', 'reading the VM config', sub { %vm_meta = read_vm_config($vmid) });
    my $json_file = "$STATE_DIR/$vmid.json";
    # What setup was given with --role and --fleet-id outranks fleet.toml and
    # tags; what it and they leave unsaid keeps the value already in the file.
    my ($given, $previous) = ({}, {});
    trap_errors($vmid, 'pre-start', "reading $STATE_DIR/$vmid.given", sub { $given = load_state_file("$STATE_DIR/$vmid.given") });
    if (!eval { $previous = load_state_file($json_file); 1 }) {
        log_event($vmid, 'pre-start', "$json_file not read: " . ($@ =~ s/\s+\z//r));
        $previous = {};
    }
    $previous = {} unless (plain_scalar($previous->{schema_version}) // '') eq $SCHEMA_VERSION;

    my $role = first_text($given->{role},
        determine_role($vmid, $fleet, \%vm_meta, $hooks), $previous->{role});
    my $fleet_id = first_text($given->{fleet_id},
        ref $fleet->{fleet} eq 'HASH' ? $fleet->{fleet}{id} : undef, $previous->{fleet_id});

    if (should_inject_any($hooks)) {
        my $ok = trap_errors($vmid, 'pre-start', "refreshing $json_file", sub {
            write_per_vm_json(
                path      => $json_file,
                vmid      => $vmid,
                hostname  => safe_hostname(),
                fleet_id  => $fleet_id,
                role      => $role,
                tags      => $vm_meta{tags},
                hooks     => $hooks,
            );
        });
        log_event($vmid, 'pre-start',
            "Refreshed $json_file (fleet=" . ($fleet_id // 'none')
            . " role=" . ($role // 'none') . ")") if $ok;
    }
    else {
        log_event($vmid, 'pre-start',
            'All inject_* flags disabled in fleet.toml [hookscript]; skipping JSON refresh');
    }

    # Previous-boot health check. Capture any crash-loop state so the
    # fleet log has a pre-start record before the new boot begins.
    # A first start, or a volume the monitor can't read, is normal here, so a
    # miss is noted in hookscript.log and not reported as a failure.
    my $output = eval { capture_monitor($vmid) };
    if (!defined $output && $@) {
        (my $why = $@) =~ s/\s+\z//;
        log_event($vmid, 'pre-start', "Previous boot health not captured: $why");
    }
    if (defined $output && length $output) {
        my $stored = eval { append_fleet_log($output); 1 };
        log_event($vmid, 'pre-start', 'Fleet log not updated: ' . ($@ =~ s/\s+\z//r)) unless $stored;
        log_event($vmid, 'pre-start', 'WARNING: previous boot was in crash-loop state')
            if $output =~ /"status"\s*:\s*"critical"/;
    }
}

sub handle_post_start {
    my ($vmid) = @_;
    log_event($vmid, 'post-start', 'VM started');
}

sub handle_post_stop {
    my ($vmid) = @_;
    log_event($vmid, 'post-stop', 'VM stopped, capturing boot health');

    trap_errors($vmid, 'post-stop', 'capturing boot health', sub {
        my $output = capture_monitor($vmid);
        unless (-x $MONITOR) {
            log_event($vmid, 'post-stop', "lamboot-pve-monitor not found (looked in /usr/bin and /usr/local/bin, and for the old name lamboot-monitor.py)");
            return;
        }
        die "the monitor printed nothing\n" unless defined $output && length $output;
        append_fleet_log($output);
        log_event($vmid, 'post-stop', 'Boot health captured');
    });
}

# ----------------------------------------------------------------------
# Fleet config + VM metadata readers
# ----------------------------------------------------------------------

# Returns a hashref (empty if the file is missing, unparsable or of another
# schema version). A file that exists but can't be used is an error, so the
# failure is logged.
sub load_fleet_config {
    my ($path) = @_;
    return {} unless -e $path;
    die "$path is not a readable regular file\n" unless -f _ && -r _;
    die "$path is larger than $MAX_TOML_BYTES bytes\n" if -s _ > $MAX_TOML_BYTES;

    my $python = find_command('python3')
        or die "python3 not found in the system directories; fleet.toml not read\n";

    my ($rc, $out) = run_bounded('python', [$python, '-I', '-c', $TOML_PROGRAM, $path]);
    die "python3 did not finish in $TIMEOUT{python}s or failed\n" unless defined $rc && $rc == 0;

    my $doc = decode_json_safe($out);
    die "python3 returned something that isn't the expected JSON\n" unless ref $doc eq 'HASH';
    die "$doc->{error}\n" if defined $doc->{error};
    return ref $doc->{data} eq 'HASH' ? $doc->{data} : {};
}

# Only the first, current section counts: a [PENDING] or snapshot section
# repeats keys with other values, and a note ('#' line) never starts with a key.
sub read_vm_config {
    my ($vmid) = @_;
    my $conf = "$CONF_DIR/$vmid.conf";
    my %meta = (name => '', tags => []);
    return %meta unless -f $conf && -r _;

    open my $fh, '<', $conf or die "cannot open $conf: $!\n";
    my ($seen_name, $seen_tags, $lines) = (0, 0, 0);
    while (defined(my $line = <$fh>)) {
        last if ++$lines > $MAX_CONF_LINES;
        chomp $line;
        last if $line =~ /\A\s*\z/ || $line =~ /\A\[/;
        next if length $line > $MAX_CONF_LINE;
        if (!$seen_name && $line =~ /\Aname:\s*(.+?)\s*\z/) {
            $meta{name} = text_of($1);
            $seen_name = 1;
        }
        elsif (!$seen_tags && $line =~ /\Atags:\s*(.+?)\s*\z/) {
            my @tags = grep { length } map { my $t = $_; $t =~ s/\A\s+|\s+\z//g; $t } split /[;,]/, $1;
            $meta{tags} = [ map { text_of($_) } @tags[0 .. ($#tags < 99 ? $#tags : 99)] ];
            $seen_tags = 1;
        }
    }
    close $fh;
    return %meta;
}

sub determine_role {
    my ($vmid, $fleet, $vm_meta, $hooks) = @_;

    # inject_role off → no role written, even if configured.
    return undef if exists $hooks->{inject_role} && !$hooks->{inject_role};

    # Explicit [roles]."<VMID>" override wins.
    if (ref $fleet->{roles} eq 'HASH') {
        my $explicit = plain_scalar($fleet->{roles}{$vmid});
        return $explicit if defined $explicit && length $explicit;
    }

    # Tag-based role matching (first match wins, stable-ordered).
    if (ref $fleet->{tags} eq 'HASH' && ref $vm_meta->{tags} eq 'ARRAY') {
        my %vm_tags = map { $_ => 1 } @{ $vm_meta->{tags} };
        for my $role_name (sort keys %{ $fleet->{tags} }) {
            my $tag_list = $fleet->{tags}{$role_name};
            next unless ref $tag_list eq 'ARRAY';
            for my $tag (@$tag_list) {
                return $role_name if defined plain_scalar($tag) && $vm_tags{$tag};
            }
        }
    }

    return undef;
}

sub should_inject_any {
    my ($hooks) = @_;
    # Defaults when [hookscript] section absent: inject everything.
    return 1 unless ref $hooks eq 'HASH' && %$hooks;
    my $a = $hooks->{inject_fleet_id} // 1;
    my $b = $hooks->{inject_role}     // 1;
    my $c = $hooks->{inject_vmid}     // 1;
    return ($a || $b || $c) ? 1 : 0;
}

# The first value that is text and not empty.
sub first_text {
    for my $v (@_) {
        my $text = plain_scalar($v);
        return $text if defined $text && length $text;
    }
    return undef;
}

# A JSON object setup or an earlier start left in the state directory, empty
# when there is no file. One that is a link, someone else's or writable by
# others isn't believed.
sub load_state_file {
    my ($path) = @_;
    my @st = lstat $path;
    return {} unless @st;
    die "not a regular file\n" unless S_ISREG($st[2]);
    die "not owned by this user, or writable by group or others\n" if $st[4] != $> || $st[2] & 022;
    die "larger than $MAX_TOML_BYTES bytes\n" if $st[7] > $MAX_TOML_BYTES;
    sysopen(my $fh, $path, O_RDONLY | O_NOFOLLOW) or die "cannot open: $!\n";
    local $/;
    my $body = <$fh>;
    close $fh;
    return decode_json_safe($body);
}

# TOML values come back as numbers, strings, booleans, lists or tables; the
# JSON only takes text.
sub plain_scalar {
    my ($v) = @_;
    return undef if !defined $v || ref $v;
    return "$v";
}

# Bytes from a config file become text so the output encoder can't double-encode.
sub text_of {
    my ($s) = @_;
    utf8::decode($s);
    return $s;
}

# ----------------------------------------------------------------------
# Per-VM JSON writer — matches lamboot-pve-setup schema v1 exactly
# ----------------------------------------------------------------------

sub write_per_vm_json {
    my %a = @_;

    my $hooks       = $a{hooks} // {};
    my $inject_vmid = $hooks->{inject_vmid}     // 1;
    my $inject_fid  = $hooks->{inject_fleet_id} // 1;
    my $inject_role = $hooks->{inject_role}     // 1;

    my @lines;
    push @lines, '{';
    push @lines, qq(  "schema_version": ) . json_str($SCHEMA_VERSION) . ',';

    push @lines, qq(  "vmid": ) . json_str($a{vmid}) . ','  if $inject_vmid;
    push @lines, qq(  "hostname": ) . json_str($a{hostname}) . ',';
    push @lines, qq(  "fleet_id": ) . json_str($a{fleet_id} // '') . ',' if $inject_fid;
    push @lines, qq(  "role": ) . json_str($a{role} // '') . ',' if $inject_role;
    push @lines, qq(  "written_by": ) . json_str("lamboot-hookscript $HOOKSCRIPT_VERSION") . ',';
    push @lines, qq(  "written_at": ) . json_str(iso_utc_now()) . ',';

    my $tags = $a{tags} // [];
    my $tags_json = '[' . join(',', map { json_str($_) } @$tags) . ']';
    push @lines, qq(  "tags_at_setup": $tags_json);

    push @lines, '}';

    my $body = join("\n", @lines) . "\n";
    utf8::encode($body);

    my $err = ensure_trusted_dir($STATE_DIR);
    die "state directory unusable: $err\n" if defined $err;
    write_file_atomically($a{path}, $body, 0644);
}

# The temporary file is created exclusively, without following a symlink, in
# the directory the final file goes into, so rename replaces the old file in
# one step and a failed write (a full disk) leaves the old file untouched.
sub write_file_atomically {
    my ($path, $body, $mode) = @_;
    my ($dir, $base) = $path =~ m{\A(.*)/([^/]+)\z} or die "bad path $path\n";

    my ($tmp, $fh);
    for my $try (1 .. 5) {
        $tmp = sprintf('%s/.%s.%d.%d.tmp', $dir, $base, $$, int(rand(1_000_000)));
        last if sysopen($fh, $tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
        undef $fh;
        die "cannot create a temporary file in $dir: $!\n" unless $!{EEXIST};
    }
    die "cannot create a temporary file in $dir\n" unless $fh;

    my $ok = eval {
        my $off = 0;
        while ($off < length $body) {
            my $n = syswrite($fh, $body, length($body) - $off, $off);
            die "write to $tmp failed: $!\n" unless defined $n;
            $off += $n;
        }
        close($fh) or die "close of $tmp failed: $!\n";
        undef $fh;
        chmod($mode, $tmp) or die "chmod $tmp failed: $!\n";
        rename($tmp, $path) or die "rename $tmp to $path failed: $!\n";
        1;
    };
    my $err = $@;
    unless ($ok) {
        close $fh if $fh;
        unlink $tmp;
        die $err;
    }
}

# A directory root creates files in must be one nobody else can change:
# owned by the user running the hook, not a symlink, not writable by group or
# others. Returns undef when it is, or a reason. A missing directory is made.
sub ensure_trusted_dir {
    my ($dir) = @_;
    my @st = lstat $dir;
    unless (@st) {
        return "$dir: $!" unless $!{ENOENT};
        my $old = umask 022;
        my $made = mkdir $dir, 0755;
        my $why = "$!";
        umask $old;
        return "cannot create $dir: $why" unless $made || -d $dir;
        @st = lstat $dir or return "$dir: $!";
    }
    return "$dir is not a directory (a symlink or a file)" unless S_ISDIR($st[2]);
    return "$dir is owned by uid $st[4], not $>" unless $st[4] == $>;
    return sprintf('%s is writable by group or others (mode %04o)', $dir, $st[2] & 07777) if $st[2] & 022;
    return undef;
}

# ----------------------------------------------------------------------
# External commands
# ----------------------------------------------------------------------

sub find_command {
    my ($name) = @_;
    for my $dir (@SYSTEM_PATH) {
        return "$dir/$name" if -f "$dir/$name" && -x _;
    }
    return undef;
}

sub capture_monitor {
    my ($vmid) = @_;
    my @st = stat $MONITOR or return undef;
    return undef unless S_ISREG($st[2]) && -x _;
    die "$MONITOR is owned by uid $st[4], not $>, or writable by group or others; not running it\n"
        if $st[4] != $> || ($st[2] & 022);

    my ($rc, $output) = run_bounded('monitor', [$MONITOR, '--vmid', $vmid, '--json']);
    die "$MONITOR did not finish in $TIMEOUT{monitor}s or failed\n" unless defined $rc && $rc == 0;
    $output =~ s/\s+\z//;
    return $output;
}

# Runs argv without a shell, in its own process group, from "/" with a fresh
# environment, and kills the group when it outlives the timeout. Returns
# (exit status, stdout), or (undef, partial stdout) on a timeout, a signal,
# oversized output or a failure to start.
sub run_bounded {
    my ($kind, $argv) = @_;
    my $timeout = $TIMEOUT{$kind};
    my $limit = 1_048_576;

    pipe(my $rd, my $wr) or return (undef, '');
    my $pid = fork();
    return (undef, '') unless defined $pid;

    if (!$pid) {
        eval {
            POSIX::setpgid(0, 0);
            close $rd;
            open(STDIN, '<', '/dev/null') or die;
            open(STDOUT, '>&', $wr) or die;
            open(STDERR, '>', '/dev/null') or die;
            chdir '/' or die;
            %ENV = (PATH => join(':', @SYSTEM_PATH), LC_ALL => 'C', LANG => 'C');
            umask 077;
            $SIG{PIPE} = 'DEFAULT';
            exec { $argv->[0] } @$argv;
        };
        POSIX::_exit(127);
    }
    close $wr;
    $child_pid = $pid;

    my $deadline = time + $timeout;
    my ($out, $over, $eof) = ('', 0, 0);
    my $rin = '';
    vec($rin, fileno($rd), 1) = 1;
    while (!$eof && !$over) {
        my $left = $deadline - time;
        last if $left <= 0;
        my $n = select(my $rout = $rin, undef, undef, $left);
        next if $n <= 0;
        my $got = sysread($rd, my $buf, 65536);
        if (!defined $got) { next if $!{EINTR}; last }
        if ($got == 0) { $eof = 1; last }
        $out .= $buf;
        $over = 1 if length($out) > $limit;
    }

    my $reaped = 0;
    if ($eof) {
        while (time <= $deadline) {
            if (waitpid($pid, POSIX::WNOHANG()) == $pid) { $reaped = 1; last }
            select(undef, undef, undef, 0.05);
        }
    }
    my $status = $?;
    unless ($reaped) {
        kill 'TERM', -$pid;
        select(undef, undef, undef, 0.3);
        kill 'KILL', -$pid;
        waitpid($pid, 0);
    }
    close $rd;
    $child_pid = undef;
    return (undef, $out) if !$reaped || $over || ($status & 127);
    return ($status >> 8, $out);
}

# ----------------------------------------------------------------------
# Logging
# ----------------------------------------------------------------------

# One failure line goes to the system log and to hookscript.log, each only if
# it can be written; neither can fail the hook.
sub report_failure {
    my ($vmid, $phase, $message) = @_;
    $message =~ s/\s+\z//;
    $message =~ s/ at \S+ line \d+\.?\z//;
    my $text = log_text($vmid, $phase, "FAILED $message (continuing; the VM start or stop is not affected)");
    log_event_text($text);
    send_to_syslog($text);
}

sub log_event {
    my ($vmid, $phase, $message) = @_;
    log_event_text(log_text($vmid, $phase, $message));
}

sub log_event_text {
    my ($text) = @_;
    return if defined $log_dir_error;
    return if append_line($HOOKSCRIPT_LOG, stamped($text));
    return if $own_log_failed++;
    send_to_syslog("cannot write $HOOKSCRIPT_LOG: $!");
}

# Everything that reaches a log is stripped of control characters and cut to
# one bounded line, so a VM name, fleet id or argument can't forge entries.
sub log_text {
    my ($vmid, $phase, $message) = @_;
    return 'VM ' . strip_controls($vmid, 20) . ' (' . strip_controls($phase, 20) . '): ' . strip_controls($message, $MAX_LOG_FIELD);
}

sub stamped {
    my ($text) = @_;
    return '[' . POSIX::strftime('%Y-%m-%dT%H:%M:%S', localtime) . "] $text";
}

sub strip_controls {
    my ($s, $max) = @_;
    $s = '' unless defined $s;
    $s =~ s/[\x00-\x1f\x7f-\x9f]/?/g;
    $s = substr($s, 0, $max) . '...' if length $s > $max;
    return $s;
}

sub send_to_syslog {
    my ($line) = @_;
    return unless $syslog_works;
    my $logger = find_command('logger') or return;
    utf8::encode($line);
    my ($rc) = run_bounded('logger', [$logger, '-t', 'lamboot-hookscript', '-p', 'daemon.err', '--', $line]);
    $syslog_works = 0 unless defined $rc;
}

sub append_fleet_log {
    my ($line) = @_;
    die $log_dir_error . "\n" if defined $log_dir_error;
    append_line($FLEET_LOG, $line) or die "cannot append to $FLEET_LOG: $!\n";
}

# Opening without following a symlink and appending in one write keeps lines
# whole when several hooks run at once.
sub append_line {
    my ($path, $line) = @_;
    utf8::encode($line);
    my $old = umask 022;
    my $ok = sysopen(my $fh, $path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0644);
    umask $old;
    return 0 unless $ok;
    my $data = "$line\n";
    my $n = syswrite($fh, $data);
    my $closed = close $fh;
    return (defined $n && $n == length $data && $closed) ? 1 : 0;
}

# ----------------------------------------------------------------------
# Utilities
# ----------------------------------------------------------------------

sub safe_hostname {
    my $h = '';
    if (open my $fh, '<', '/proc/sys/kernel/hostname') {
        $h = <$fh> // '';
        close $fh;
    }
    chomp $h;
    return length $h ? $h : 'unknown';
}

sub iso_utc_now {
    return POSIX::strftime('%Y-%m-%dT%H:%M:%SZ', gmtime);
}

# JSON string emitter — escapes the subset of characters JSON actually
# requires. Avoids pulling in JSON::PP as a hard dependency for output.
sub json_str {
    my ($s) = @_;
    $s = '' unless defined $s;
    $s =~ s/\\/\\\\/g;
    $s =~ s/"/\\"/g;
    $s =~ s/\x08/\\b/g;
    $s =~ s/\x0c/\\f/g;
    $s =~ s/\n/\\n/g;
    $s =~ s/\r/\\r/g;
    $s =~ s/\t/\\t/g;
    $s =~ s/([\x00-\x1f\x7f])/sprintf('\\u%04x', ord($1))/ge;
    return qq("$s");
}

# JSON::PP ships with Perl 5.14 and later.
sub decode_json_safe {
    my ($s) = @_;
    return {} unless defined $s;
    require JSON::PP;
    my $obj = JSON::PP->new->utf8->decode($s);
    return ref $obj eq 'HASH' ? $obj : {};
}

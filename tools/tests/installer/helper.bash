# Shared bats helper for the lamboot-install unit suite.
#
# Loads the installer's FUNCTIONS (via the sourcing guard added to
# tools/lamboot-install — when sourced, it skips arg dispatch / the root check /
# main) so each pure function can be exercised in isolation, and provides a
# minimal mock-command mechanism so functions that shell out to efibootmgr /
# file / lsblk / etc. see canned output.
#
# This is a DUAL-CONTRACT suite: each function carries both "must-reject"
# (security) and "must-accept across the support matrix" (flexibility — distros,
# firmware/efibootmgr versions, ESP layouts, update/upgrade scenarios).

LAMBOOT_INSTALL="${BATS_TEST_DIRNAME}/../../lamboot-install"

# Source the installer's definitions. The script sets `set -uo pipefail` at load
# time; relax it afterwards so bats' own infrastructure (which references some
# unset vars) is unaffected. The functions under test use `local` throughout and
# are exercised explicitly, so this does not change what they do.
load_installer() {
    # The installer sets `trap _lamboot_cleanup EXIT` at load time, which would
    # replace bats' own EXIT trap. bats reports a failing test from that trap,
    # so without restoring it a failed assertion vanished: The run only warned
    # "Executed N instead of expected M tests" and exited 1, naming nothing.
    local bats_exit_trap
    bats_exit_trap=$(trap -p EXIT)
    # shellcheck disable=SC1090
    source "$LAMBOOT_INSTALL"
    eval "${bats_exit_trap:-trap - EXIT}"
    set +u +o pipefail
    # The installer's top-level `declare -A MANIFEST_HASHES` / `declare -a ...`
    # run while sourced INSIDE bats' setup() function, so they create
    # function-local arrays that vanish when setup() returns — and in the test
    # body MANIFEST_HASHES would then be a plain INDEXED array, making
    # read_manifest's `MANIFEST_HASHES["EFI/LamBoot/..."]=` evaluate the slashed
    # key as arithmetic and abort the shell. Re-declare them as true globals with
    # the right types (empty here, so no data loss) to match how the installer
    # behaves when executed (not sourced) in production.
    declare -gA MANIFEST_HASHES
    declare -ga MANIFEST_ENTRIES
}

# Prepend a private mock-command directory to PATH. Call once in setup().
setup_mock_path() {
    MOCK_BIN="${BATS_TEST_TMPDIR}/mockbin"
    mkdir -p "$MOCK_BIN"
    PATH="${MOCK_BIN}:${PATH}"
    export PATH
}

# mock_stdout_var NAME ENVVAR — install a mock command `NAME` that prints the
# (possibly multi-line, tab-bearing) contents of environment variable ENVVAR
# verbatim and exits 0. The test sets ENVVAR per case. Using an env var avoids
# the quoting hazards of embedding fixtures into the mock script body.
mock_stdout_var() {
    local name="$1" envvar="$2"
    cat > "${MOCK_BIN}/${name}" <<EOF
#!/usr/bin/env bash
[ -n "\${${envvar}-}" ] && printf '%s\n' "\${${envvar}}"
exit 0
EOF
    chmod +x "${MOCK_BIN}/${name}"
}

# mock_rc NAME ENVVAR — install a mock command `NAME` that ignores its args and
# exits with the numeric return code held in environment variable ENVVAR
# (default 0 when unset/empty). For commands the function-under-test branches on
# by exit status rather than stdout (mountpoint -q, etc.).
mock_rc() {
    local name="$1" envvar="$2"
    cat > "${MOCK_BIN}/${name}" <<EOF
#!/usr/bin/env bash
exit "\${${envvar}:-0}"
EOF
    chmod +x "${MOCK_BIN}/${name}"
}

# mock_mount_table — install path-aware `mountpoint` and `findmnt` mocks that
# answer from environment variable MOCK_MOUNTS, one "TARGET FSTYPE SOURCE" line
# per mount: `mountpoint -q PATH` succeeds when PATH is a TARGET, and
# `findmnt -n -o FSTYPE|SOURCE PATH` prints that mount's column. Tests of --root
# put the live system's own mounts in the table too, so code that asks about
# the live system instead of the target gets a wrong answer.
mock_mount_table() {
    cat > "${MOCK_BIN}/mountpoint" <<'EOF'
#!/usr/bin/env bash
path="${!#}"
while read -r target _; do
    [ "$target" = "$path" ] && exit 0
done <<< "$MOCK_MOUNTS"
exit 1
EOF
    cat > "${MOCK_BIN}/findmnt" <<'EOF'
#!/usr/bin/env bash
col="" path=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) col="$2"; shift 2 ;;
        -*) shift ;;
        *) path="$1"; shift ;;
    esac
done
while read -r target fstype source; do
    [ "$target" = "$path" ] || continue
    case "$col" in
        FSTYPE) echo "$fstype" ;;
        SOURCE) echo "$source" ;;
    esac
    exit 0
done <<< "$MOCK_MOUNTS"
exit 1
EOF
    chmod +x "${MOCK_BIN}/mountpoint" "${MOCK_BIN}/findmnt"
}

# mounts LINE... — add mounts to MOCK_MOUNTS.
mounts() {
    local line
    for line in "$@"; do
        MOCK_MOUNTS="${MOCK_MOUNTS}"$'\n'"${line}"
    done
    export MOCK_MOUNTS
}

# mock_absent NAME — shadow a real command so `command -v NAME` fails and the
# function-under-test takes its tool-missing degradation path. Implemented by
# pointing NAME at a non-executable stub is unreliable; instead we rely on a
# clean MOCK_BIN-only PATH set by the caller for that case.
# (For "tool absent" cases, tests set PATH="$MOCK_BIN" with only the needed
# mocks present, so an un-mocked tool genuinely is not found.)

# lb FUNC [args...] — call a sourced installer function, capturing stdout into
# $output and exit status into $status. Use this instead of bats' `run`: the
# installer defines its own run() (the dry-run wrapper), which shadows bats' run
# when the script is sourced.
lb() {
    # `if` consumes the non-zero exit so bats' per-test errexit does not abort
    # the body the instant the function-under-test legitimately returns non-zero
    # (e.g. a security reject). Both branches are assignments (exit 0), so lb
    # itself always returns 0; the real assertion is on $status afterwards.
    if output="$("$@" 2>/dev/null)"; then status=0; else status=$?; fi
}

# lbq FUNC [args...] — like lb, but runs FUNC IN THE CURRENT SHELL (not a
# command-substitution subshell), so global side-effects (MANIFEST_HASHES,
# MANIFEST_VERSION, etc.) persist for assertions afterwards. Placing FUNC in an
# `&&`/`||` list also suppresses bats' per-test errexit INSIDE FUNC, matching
# production (the installer runs without `set -e`); a function written for that
# environment would otherwise abort under bats on an internal non-zero command
# (e.g. read_manifest's `while read` reaching EOF). $status holds the real rc.
lbq() {
    "$@" && status=0 || status=$?
    return 0
}

# restrict_tools_excluding TOOL... — rebuild the REAL-tool portion of PATH as a
# curated toolbox of symlinks that EXCLUDES the named commands, so
# `command -v <name>` genuinely fails and the function-under-test takes its
# tool-missing degradation path (BusyBox/Alpine rescue, minimal container).
# MOCK_BIN (from setup_mock_path) is kept in front so explicit mocks still win —
# e.g. you can exclude the real `file` from the toolbox AND install a mock
# `file` that reports PE32+, or exclude it entirely to force the od fallback.
# The toolbox lists every coreutil the installer's pure functions actually call,
# plus cp and mv for atomic_copy and openssl for the shim's db check.
restrict_tools_excluding() {
    local d="${BATS_TEST_TMPDIR}/toolbox"
    rm -rf "$d"; mkdir -p "$d"
    local excl=" $* "
    local t p
    for t in bash sh env od tr grep sed head tail cat printf cut sort uniq \
             sha256sum stat df findmnt lsblk mountpoint file strings iconv \
             chmod mkdir rm ln seq date dirname basename readlink \
             cp mv openssl mktemp touch awk; do
        case "$excl" in *" $t "*) continue ;; esac
        p=$(command -v "$t" 2>/dev/null) && ln -sf "$p" "$d/$t"
    done
    if [ -n "${MOCK_BIN:-}" ]; then PATH="${MOCK_BIN}:${d}"; else PATH="$d"; fi
    export PATH
}

# mock_findmnt_mountinfo — install a `findmnt` that answers from a mountinfo
# table in environment variable MOCK_MOUNTINFO, in the real /proc/self/mountinfo
# layout, the way util-linux does: a path argument matches every mount at
# exactly that path, so a stacked mount prints its lines in table order, while
# --target picks the last mount at the longest matching path. SOURCE carries
# the "[/subvolume]" suffix on a btrfs mount whose root isn't "/", and OPTIONS
# joins the mount's options with its filesystem's. With MOCK_MOUNTINFO_FILE set
# the table is read from that file on every call, so a test can change it
# mid-run, as triggering an automount does. UUID comes from
# MOCK_FS_UUID, which stands in for blkid. A mock of the real tool's shape
# catches code that parses what findmnt prints instead of what the kernel
# reports.
mock_findmnt_mountinfo() {
    cat > "${MOCK_BIN}/findmnt" <<'EOF2'
#!/usr/bin/env bash
cols="" path="" by_target=0
while [ $# -gt 0 ]; do
    case "$1" in
        -o|-no) cols="$2"; shift 2 ;;
        --target) by_target=1; path="$2"; shift 2 ;;
        -*) shift ;;
        *) path="$1"; shift ;;
    esac
done
[ -n "$path" ] || exit 1
{ if [ -n "${MOCK_MOUNTINFO_FILE:-}" ]; then cat "$MOCK_MOUNTINFO_FILE"; else printf '%s\n' "$MOCK_MOUNTINFO"; fi; } | awk -v path="$path" -v by_target="$by_target" \
    -v cols="$cols" -v uuid="${MOCK_FS_UUID:-}" '
function under(mp, p) { return mp == "/" || p == mp || index(p, mp "/") == 1 }
{
    for (i = 1; i <= NF && $i != "-"; i++) ;
    if (i > NF) next
    n++
    root[n] = $4; mp[n] = $5; vopts[n] = $6
    fstype[n] = $(i + 1); src[n] = $(i + 2); sopts[n] = $(i + 3)
}
END {
    pick = 0; best = -1
    for (k = 1; k <= n; k++) {
        if (by_target) {
            if (under(mp[k], path) && length(mp[k]) >= best) { pick = k; best = length(mp[k]) }
        }
    }
    for (k = 1; k <= n; k++) {
        if (by_target ? k != pick : mp[k] != path) continue
        m = split(cols, c, ",")
        line = ""
        for (j = 1; j <= m; j++) {
            if (c[j] == "SOURCE") { v = src[k]; if (fstype[k] == "btrfs" && root[k] != "/") v = v "[" root[k] "]" }
            else if (c[j] == "UUID") v = uuid
            else if (c[j] == "FSTYPE") v = fstype[k]
            else if (c[j] == "FSROOT") v = root[k]
            else if (c[j] == "TARGET") v = mp[k]
            else if (c[j] == "OPTIONS") v = vopts[k] "," sopts[k]
            else v = ""
            line = line (j > 1 ? " " : "") v
        }
        print line
        found = 1
    }
    exit found ? 0 : 1
}'
EOF2
    chmod +x "${MOCK_BIN}/findmnt"
    cat > "${MOCK_BIN}/mountpoint" <<'EOF2'
#!/usr/bin/env bash
path="${!#}"
{ if [ -n "${MOCK_MOUNTINFO_FILE:-}" ]; then cat "$MOCK_MOUNTINFO_FILE"; else printf '%s\n' "$MOCK_MOUNTINFO"; fi; } \
    | awk -v p="$path" '$5 == p { found = 1 } END { exit found ? 0 : 1 }'
EOF2
    chmod +x "${MOCK_BIN}/mountpoint"
}

# btrfs_root_shape NAME — set MOCK_MOUNTINFO (the root's line), the `btrfs`
# mock's answers and BTRFS_EXPECT (the rootflags= the root needs, empty for
# none) for one real-world btrfs root layout. The root's line is what the
# kernel writes: field 4 is the directory the mount shows, the filesystem
# options carry subvolid= and subvol= for the subvolume.
btrfs_root_shape() {
    local fsopts="rw,compress=zstd:3,ssd,discard=async,space_cache=v2"
    MOCK_BTRFS_SHOW="" MOCK_BTRFS_DEFAULT="ID 5 (FS_TREE)" BTRFS_EXPECT=""
    case "$1" in
        at-subvolume)
            MOCK_MOUNTINFO="37 1 0:33 /@ / rw,relatime shared:1 - btrfs /dev/vda3 ${fsopts},subvolid=256,subvol=/@"
            BTRFS_EXPECT="rootflags=subvol=@" ;;
        fedora-root)
            MOCK_MOUNTINFO="37 1 0:33 /root / rw,relatime shared:1 - btrfs /dev/vda3 ${fsopts},subvolid=257,subvol=/root"
            BTRFS_EXPECT="rootflags=subvol=root" ;;
        opensuse-snapshot)
            MOCK_MOUNTINFO="37 1 0:33 /@/.snapshots/1/snapshot / rw,relatime shared:1 - btrfs /dev/vda3 ${fsopts},subvolid=268,subvol=/@/.snapshots/1/snapshot"
            BTRFS_EXPECT="rootflags=subvol=@/.snapshots/1/snapshot" ;;
        top-level)
            MOCK_MOUNTINFO="37 1 0:33 / / rw,relatime shared:1 - btrfs /dev/vda3 ${fsopts},subvolid=5,subvol=/" ;;
        top-level-not-default)
            MOCK_MOUNTINFO="37 1 0:33 / / rw,relatime shared:1 - btrfs /dev/vda3 ${fsopts},subvolid=5,subvol=/"
            MOCK_BTRFS_DEFAULT="ID 256 gen 40 top level 5 path @"
            BTRFS_EXPECT="rootflags=subvolid=5" ;;
        bind-of-subvolume)
            # The top level mounted elsewhere, its @ directory bound as the root.
            MOCK_MOUNTINFO="37 1 0:33 /@ / rw,relatime shared:1 - btrfs /dev/vda3 ${fsopts},subvolid=5,subvol=/"
            MOCK_BTRFS_SHOW="@"
            BTRFS_EXPECT="rootflags=subvol=@" ;;
        bind-of-directory)
            MOCK_MOUNTINFO="37 1 0:33 /@/var/lib/machines/root / rw,relatime shared:1 - btrfs /dev/vda3 ${fsopts},subvolid=256,subvol=/@"
            MOCK_BTRFS_SHOW="" ;;
        spaced-path)
            MOCK_MOUNTINFO="37 1 0:33 /my\\040root / rw,relatime shared:1 - btrfs /dev/vda3 ${fsopts},subvolid=259,subvol=/my\\040root" ;;
        luks)
            MOCK_MOUNTINFO="37 1 0:33 /@ / rw,relatime shared:1 - btrfs /dev/mapper/cryptroot ${fsopts},subvolid=256,subvol=/@"
            BTRFS_EXPECT="rootflags=subvol=@" ;;
        *) echo "unknown shape $1" >&2; return 1 ;;
    esac
    # BTRFS_MP moves the root's mount point, as under --root.
    MOCK_MOUNTINFO="${MOCK_MOUNTINFO/ \/ rw,relatime/ ${BTRFS_MP:-/} rw,relatime}"
    export MOCK_MOUNTINFO MOCK_BTRFS_SHOW MOCK_BTRFS_DEFAULT
    cat > "${MOCK_BIN}/btrfs" <<'EOF2'
#!/usr/bin/env bash
case "$1 $2" in
    "subvolume show") [ -n "$MOCK_BTRFS_SHOW" ] || exit 1; echo "$MOCK_BTRFS_SHOW" ;;
    "subvolume get-default") echo "$MOCK_BTRFS_DEFAULT" ;;
    *) exit 1 ;;
esac
EOF2
    chmod +x "${MOCK_BIN}/btrfs"
}

# mock_stat_proc_root SAME — shadow stat the way the real one behaves for
# /proc/1/root: that path is a symlink, so without -L stat describes the procfs
# link (a device and inode of its own), and with -L it describes the directory
# PID 1's root is. SAME=yes puts PID 1's root at the same directory as this
# process's /, as on a host; SAME=no puts it elsewhere, as in a chroot.
mock_stat_proc_root() {
    MOCK_ROOT_SAME="$1"
    export MOCK_ROOT_SAME
    cat > "${MOCK_BIN}/stat" <<'EOF2'
#!/usr/bin/env bash
follow=0 path=""
for a in "$@"; do
    case "$a" in
        -L) follow=1 ;;
        -*) ;;
        *) path="$a" ;;
    esac
done
case "$path" in
    /) echo "64768:256" ;;
    /proc/1/root)
        if (( follow )); then
            [ "$MOCK_ROOT_SAME" = yes ] && echo "64768:256" || echo "64768:9000"
        else
            echo "23:8314"
        fi ;;
    *) exit 1 ;;
esac
EOF2
    chmod +x "${MOCK_BIN}/stat"
}

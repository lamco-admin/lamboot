# Harness for tools/lamboot-hookscript.pl.
#
# The hook runs as root on a Proxmox host. These tests run it as an ordinary
# user against a scratch root (LAMBOOT_HOOK_TEST_ROOT, honored by the hook only
# when it isn't root): the state, log and config directories sit under the
# root, and the hook looks for python3, logger and friends only in $ROOT/bin.
# Every stub there appends one line per call to $CALLS, so a test can say
# what the hook ran and with which arguments.
#
# Run with TMPDIR on a disk you don't mind: TMPDIR=/var/tmp/lbtools-w6 bats ...

HOOK="${HOOK_UNDER_TEST:-${BATS_TEST_DIRNAME}/../../lamboot-hookscript.pl}"

hook_setup() {
    ROOT="${BATS_TEST_TMPDIR}/root"
    CALLS="${ROOT}/calls.log"
    MARKER="${BATS_TEST_TMPDIR}/marker"
    mkdir -p "$ROOT"/{bin,var/lib/lamboot,var/log/lamboot,etc/lamboot,etc/pve/qemu-server,usr/local/bin}
    chmod 755 "$ROOT" "$ROOT"/{bin,var,var/lib,var/lib/lamboot,var/log,var/log/lamboot,etc,etc/lamboot,etc/pve,etc/pve/qemu-server,usr,usr/local,usr/local/bin}
    : > "$CALLS"
    # LOG and STATE are read by the test files that load this helper.
    # shellcheck disable=SC2034
    LOG="${ROOT}/var/log/lamboot/hookscript.log"
    # shellcheck disable=SC2034
    STATE="${ROOT}/var/lib/lamboot"
    export LAMBOOT_HOOK_TEST_ROOT="$ROOT"
    # The hook ignores PATH; this lets a copy of an older hook, which doesn't,
    # run against the same stubs for a before-and-after comparison.
    export PATH="${ROOT}/bin:${PATH}"
    export LAMBOOT_HOOK_TEST_TIMEOUT=3
    stub logger <<'BODY'
exit 0
BODY
}

# stub NAME < body: a command in $ROOT/bin that records its call, then runs body.
stub() {
    local f="${ROOT}/bin/$1"
    {
        printf '#!/bin/bash\n'
        printf 'CALLS=%q\n' "$CALLS"
        # shellcheck disable=SC2016
        printf '{ printf "%%s" "${0##*/}"; printf " [%%q]" "$@"; echo; } >> "$CALLS"\n'
        cat
    } > "$f"
    chmod 755 "$f"
}

# stub_real_python: python3 that records the call, its directory and the
# PYTHON*/TMPDIR variables it was given, then runs the system interpreter.
stub_real_python() {
    stub python3 <<BODY
{ echo "cwd=\$(pwd -P)"; echo "umask=\$(umask)"; env | grep -E '^(PYTHON|TMPDIR|PERL5LIB|LD_)' || true; } >> "${ROOT}/python-env.log"
exec /usr/bin/python3 "\$@"
BODY
}

# stub_monitor: the hook scrubs the environment, so the call log's path is
# written into the stub itself.
stub_monitor() {
    cat > "${ROOT}/usr/local/bin/lamboot-monitor.py" <<BODY
#!/bin/bash
echo "monitor [\$*]" >> "${CALLS}"
echo '{"vmid": 100, "status": "healthy"}'
BODY
    chmod 755 "${ROOT}/usr/local/bin/lamboot-monitor.py"
}

write_fleet_toml() {
    cat > "${ROOT}/etc/lamboot/fleet.toml" <<'TOML'
schema_version = 1

[fleet]
id = "prod-eu"

[tags]
web = ["frontend"]
database = ["db"]

[hookscript]
inject_vmid = true
inject_fleet_id = true
inject_role = true
TOML
}

write_vm_conf() {
    local vmid="$1"
    shift
    printf '%s\n' "$@" > "${ROOT}/etc/pve/qemu-server/${vmid}.conf"
}

# plant_hostile DIR: modules that record being imported in $MARKER. Python
# imports them for the name `json`, `tomllib` and friends if DIR is on its
# module path.
plant_hostile() {
    mkdir -p "$1"
    local m
    for m in json tomllib tomli sitecustomize usercustomize; do
        printf 'open(%s, "a").write("%s\\n")\n' "'${MARKER}'" "$m" > "$1/$m.py"
    done
}

# run_hook VMID PHASE: separate stdout and stderr, in $output and $stderr.
run_hook() {
    run --separate-stderr perl "$HOOK" "$@"
}

# Harness for tools/lamboot-monitor.py.
#
# The monitor runs as root on a Proxmox node. These tests run it as an ordinary
# user against a scratch root (LAMBOOT_MONITOR_TEST_ROOT, honored only when the
# user isn't root): VM configs, pid files, QMP sockets, the state directory and
# every command it runs (pvesm, virt-fw-vars, qemu-img) live under the root.
# Each stub appends one line per call to $CALLS.
#
# Run with TMPDIR on a disk you don't mind: TMPDIR=/var/tmp/lbtools-w6b bats ...

MONITOR="${MONITOR_UNDER_TEST:-${BATS_TEST_DIRNAME}/../../lamboot-monitor.py}"
MAKE_VARSTORE="${BATS_TEST_DIRNAME}/make_varstore.py"

monitor_setup() {
    ROOT="${MONITOR_ROOT:-${BATS_TEST_TMPDIR}/root}"
    CALLS="${ROOT}/calls.log"
    # STATE and CONF are read by the test files that load this helper.
    # shellcheck disable=SC2034
    STATE="${ROOT}/var/lib/lamboot-monitor"
    # shellcheck disable=SC2034
    CONF="${ROOT}/etc/pve/qemu-server"
    mkdir -p "$ROOT"/{bin,volmap,vols,proc/sys/kernel,var/run/qemu-server,etc/lamboot,etc/pve/qemu-server,var/lib}
    chmod 755 "$ROOT" "$ROOT"/{bin,volmap,vols,proc,proc/sys,proc/sys/kernel,var,var/run,var/run/qemu-server,etc,etc/lamboot,etc/pve,etc/pve/qemu-server,var/lib}
    : > "$CALLS"
    printf 'pve-test\n' > "$ROOT/proc/sys/kernel/hostname"
    export LAMBOOT_MONITOR_TEST_ROOT="$ROOT"
    # The monitor ignores PATH; this lets a copy of an older monitor, which
    # doesn't, run against the same stubs for a before-and-after comparison.
    export PATH="${ROOT}/bin:${PATH}"
    stub pvesm <<'BODY'
if [ "$1" = path ]; then
    f="$ROOT/volmap/$(printf '%s' "$2" | tr ':/' '__')"
    [ -e "$f" ] && { cat "$f"; exit 0; }
    exit 2
fi
exit 1
BODY
    stub virt-fw-vars <<'BODY'
exec /usr/bin/virt-fw-vars "$@"
BODY
    stub qemu-img <<'BODY'
exec /usr/bin/qemu-img "$@"
BODY
}

# stub NAME < body: a command in $ROOT/bin that records its call, then runs body.
stub() {
    local f="${ROOT}/bin/$1"
    {
        printf '#!/bin/bash\n'
        printf 'ROOT=%q\nCALLS=%q\n' "$ROOT" "$CALLS"
        # shellcheck disable=SC2016
        printf '{ printf "%%s" "${0##*/}"; printf " [%%q]" "$@"; echo; } >> "$CALLS"\n'
        cat
    } > "$f"
    chmod 755 "$f"
}

# add_vm VMID LINE...: the VM's config file, one line per argument.
add_vm() {
    local vmid="$1"
    shift
    printf '%s\n' "$@" > "${CONF}/${vmid}.conf"
}

# add_efidisk VMID STORE... : a plain OVMF VM whose efidisk0 volume file holds
# a store built from the given specs (see make_varstore.py). Echoes nothing.
add_efidisk() {
    local vmid="$1"
    shift
    python3 -I "$MAKE_VARSTORE" "${ROOT}/vols/${vmid}.fd" "$@"
    add_volume "local-lvm:vm-${vmid}-disk-0" "${ROOT}/vols/${vmid}.fd"
    add_vm "$vmid" "bios: ovmf" "name: vm${vmid}" "efidisk0: local-lvm:vm-${vmid}-disk-0,efitype=4m,size=4M"
}

# add_volume VOLID PATH: what `pvesm path VOLID` prints.
add_volume() {
    printf '%s\n' "$2" > "${ROOT}/volmap/$(printf '%s' "$1" | tr ':/' '__')"
}

# set_running VMID: a pid file and a /proc entry that look like QEMU's.
set_running() {
    local vmid="$1" pid="${2:-4242}"
    echo "$pid" > "${ROOT}/var/run/qemu-server/${vmid}.pid"
    mkdir -p "${ROOT}/proc/${pid}"
    printf '/usr/bin/kvm\0-id\0%s\0-name\0vm%s,debug-threads=on\0' "$vmid" "$vmid" > "${ROOT}/proc/${pid}/cmdline"
}

run_monitor() {
    run --separate-stderr python3 -I "$MONITOR" "$@"
}

# GOOD_VARS: a guest that reported a good boot: state 2, counter 0, success seen.
GOOD_VARS=(LamBootState=02 LamBootCrashCount=00 LamBootSuccessSeen=01 LamBootLastEntry=666564 LamBootVersion=01110000
           LamBootTimestamp=ea070c180e1e0500)

# json_field JSON PYEXPR: evaluate an expression over the parsed output (as `d`).
json_field() {
    printf '%s' "$1" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$2"
}

webhook_start() {
    WH="${BATS_TEST_TMPDIR}/webhook"
    mkdir -p "$WH"
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WH/key.pem" -out "$WH/cert.pem" -days 2 \
        -subj "/CN=localhost" -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1
    # The server is a child of this test (it exits when the test's shell does, and
    # when $WH is removed), and stays in the test run's process group so a group
    # kill reaches it. 3>&- keeps bats's output descriptor from being held open.
    python3 -I "${BATS_TEST_DIRNAME}/webhook_server.py" "$WH/cert.pem" "$WH/key.pem" "$WH" \
        </dev/null >"$WH/server.log" 2>&1 3>&- &
    WEBHOOK_PID=$!
    local i
    for i in $(seq 100); do [ -s "$WH/port" ] && break; sleep 0.1; done
    [ -s "$WH/port" ] || { cat "$WH/server.log" >&2; return 1; }
    WEBHOOK_URL="https://127.0.0.1:$(cat "$WH/port")/hook"
    export SSL_CERT_FILE="$WH/cert.pem"
}

webhook_stop() {
    [ -n "${WH:-}" ] || return 0
    touch "$WH/stop"
    [ -n "${WEBHOOK_PID:-}" ] || return 0
    kill "$WEBHOOK_PID" 2>/dev/null || true
    wait "$WEBHOOK_PID" 2>/dev/null || true
}

# webhook_posts: how many alerts the receiver got.
webhook_posts() {
    [ -f "$WH/received" ] || { echo 0; return; }
    grep -vc '^AUTH ' "$WH/received" || true
}

bats_require_minimum_version 1.5.0

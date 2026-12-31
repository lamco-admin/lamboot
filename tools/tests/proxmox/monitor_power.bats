#!/usr/bin/env bats
# Running or stopped (T3-13): from the pid file as Proxmox's own check does
# it, and QEMU's finer status over QMP when the socket answers. A QMP
# failure never turns a running VM into "stopped".

load monitor_helper

setup() {
    # An AF_UNIX path holds 107 bytes, which a long TMPDIR leaves no room for.
    MONITOR_ROOT=$(mktemp -d /var/tmp/lbq.XXXXXX)
    monitor_setup
    add_efidisk 100 "${GOOD_VARS[@]}"
}

teardown() {
    rm -rf -- "${MONITOR_ROOT:?}"
}

start_qmp() {
    python3 -I "${BATS_TEST_DIRNAME}/qmp_server.py" "$ROOT/var/run/qemu-server/100.qmp" "$1" "${2:-events}" \
        </dev/null >/dev/null 2>&1 3>&- &
    local i
    for i in $(seq 50); do [ -e "$ROOT/var/run/qemu-server/100.qmp.ready" ] && return 0; sleep 0.1; done
    return 1
}

@test "no pid file: stopped" {
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["qmp_status"]')" = stopped ]
}

@test "a stale pid file (no such process): stopped" {
    echo 4242 > "$ROOT/var/run/qemu-server/100.pid"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["qmp_status"]')" = stopped ]
}

@test "a pid that belongs to another VM's QEMU: stopped" {
    set_running 101 4242
    mv "$ROOT/var/run/qemu-server/101.pid" "$ROOT/var/run/qemu-server/100.pid"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["qmp_status"]')" = stopped ]
}

@test "a running VM with no QMP socket: running, from the pid" {
    set_running 100
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["qmp_status"]')" = running ]
}

@test "QMP's status word wins, though events come before the greeting and each reply" {
    set_running 100
    start_qmp paused
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["qmp_status"]')" = paused ]
}

@test "a QMP socket that hangs up leaves a running VM running" {
    set_running 100
    start_qmp running close
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["qmp_status"]')" = running ]
}

@test "a QMP socket that never answers costs seconds, not a hang, and the VM stays running" {
    set_running 100
    start_qmp running silent
    run --separate-stderr timeout 30 python3 -I "$MONITOR" --json
    [ "$(json_field "$output" 'd[0]["qmp_status"]')" = running ]
}

@test "an unreadable pid file is unknown, not stopped" {
    printf 'abc\n' > "$ROOT/var/run/qemu-server/100.pid"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["qmp_status"]')" = unknown ]
}

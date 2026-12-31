#!/usr/bin/env bats
#
# Proxmox aborts a VM start when its pre-start hook exits non-zero (to be
# confirmed in the lab, scenario L26), so a hook that dies on a full disk or a
# read-only state directory takes the VM down with it. The hookscript is a
# convenience that refreshes a JSON file; it must never be the reason a VM
# doesn't start or stop.
#
# For every phase and every failure below: exit status 0, nothing on stdout or
# stderr, one line in the system log and one in hookscript.log (when they can
# be written), and no leftover temporary file in the state directory.

bats_require_minimum_version 1.5.0

load hook_helper

PHASES="pre-start post-start pre-stop post-stop"

setup() {
    hook_setup
    stub_monitor
    write_fleet_toml
    write_vm_conf 100 'name: web1' 'tags: frontend;prod'
}

# every_phase_is_harmless: all four phases exit 0 and print nothing.
every_phase_is_harmless() {
    local phase
    for phase in $PHASES; do
        run_hook 100 "$phase"
        if [ "$status" -ne 0 ] || [ -n "$output" ] || [ -n "$stderr" ]; then
            echo "phase $phase: status=$status stdout=[$output] stderr=[$stderr]" >&2
            return 1
        fi
    done
}

# failure_lines FILE: the number of FAILED lines in FILE.
failure_lines() { grep -c 'FAILED' "$1" || true; }

no_temp_files_left() { [ -z "$(find "$STATE" -name '.*' -type f)" ]; }

# ===========================================================================
# The state directory
# ===========================================================================

@test "never blocks: a state directory nobody can write to" {
    stub_real_python
    chmod 555 "$STATE"
    every_phase_is_harmless
    : > "$LOG"
    : > "$CALLS"
    run_hook 100 pre-start
    [ "$status" -eq 0 ]
    [ ! -e "${STATE}/100.json" ]
    [ "$(failure_lines "$LOG")" -eq 1 ]
    grep -q 'VM 100 (pre-start): FAILED' "$LOG"
    [ "$(grep -c '^logger ' "$CALLS")" -eq 1 ]
    grep -q '^logger \[-t\] \[lamboot-hookscript\]' "$CALLS"
}

@test "never blocks: a full disk (writes past 1 KiB fail), the old JSON survives" {
    stub_real_python
    printf '{"old": true}\n' > "${STATE}/100.json"
    write_vm_conf 100 'name: web1' "tags: $(seq -f 'a-fairly-long-tag-name-%g' -s ';' 1 100)"
    local phase
    for phase in $PHASES; do
        run --separate-stderr bash -c 'ulimit -f 1; exec perl "$0" 100 "$1"' "$HOOK" "$phase"
        [ "$status" -eq 0 ]
        [ -z "$output" ]
        [ -z "$stderr" ]
    done
    grep -qx '{"old": true}' "${STATE}/100.json"
    no_temp_files_left
    [ "$(failure_lines "$LOG")" -ge 1 ]
}

@test "a full disk with no earlier JSON leaves no file at all, and never logs 'Refreshed' (LABP-06)" {
    # The 0.8.4 hook left an empty 100.json on a full disk and logged
    # "Refreshed"; the guest would then read an empty fw_cfg file.
    stub_real_python
    write_vm_conf 100 'name: web1' "tags: $(seq -f 'a-fairly-long-tag-name-%g' -s ';' 1 100)"
    run --separate-stderr bash -c 'ulimit -f 1; exec perl "$0" 100 pre-start' "$HOOK"
    [ "$status" -eq 0 ]
    [ ! -e "${STATE}/100.json" ]
    no_temp_files_left
    ! grep -q 'Refreshed' "$LOG"
    [ "$(failure_lines "$LOG")" -eq 1 ]
}

@test "the per-VM JSON is never empty at any moment a reader could open it (written whole, then renamed)" {
    stub_real_python
    write_vm_conf 100 'name: web1' 'tags: web'
    run --separate-stderr perl "$HOOK" 100 pre-start
    [ "$status" -eq 0 ]
    [ -s "${STATE}/100.json" ]
    python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "${STATE}/100.json"
    grep -q 'rename' "$HOOK"
}

@test "never blocks: a state directory that is a symlink is refused and not followed" {
    stub_real_python
    rmdir "$STATE"
    mkdir "${ROOT}/elsewhere"
    ln -s "${ROOT}/elsewhere" "$STATE"
    every_phase_is_harmless
    [ -z "$(ls -A "${ROOT}/elsewhere")" ]
    grep -q 'FAILED' "$LOG"
}

@test "never blocks: a group-writable state directory is refused" {
    stub_real_python
    chmod 775 "$STATE"
    every_phase_is_harmless
    [ ! -e "${STATE}/100.json" ]
    grep -q 'FAILED' "$LOG"
}

@test "never blocks: a state directory that is a regular file" {
    stub_real_python
    rmdir "$STATE"
    : > "$STATE"
    every_phase_is_harmless
    grep -q 'FAILED' "$LOG"
}

@test "never blocks: a missing state directory is created with mode 0755" {
    stub_real_python
    rmdir "$STATE"
    every_phase_is_harmless
    [ -d "$STATE" ]
    [ "$(stat -c %a "$STATE")" = 755 ]
    [ -f "${STATE}/100.json" ]
}

@test "never blocks: a stray directory where the JSON goes" {
    stub_real_python
    mkdir "${STATE}/100.json"
    every_phase_is_harmless
    grep -q 'FAILED' "$LOG"
    no_temp_files_left
}

# ===========================================================================
# External commands: absent, failing, hung
# ===========================================================================

@test "never blocks: python3 is missing, the JSON is still written without fleet data" {
    every_phase_is_harmless
    grep -q '"fleet_id": ""' "${STATE}/100.json"
    grep -q 'FAILED' "$LOG"
}

@test "never blocks: python3 fails" {
    stub python3 <<'BODY'
exit 1
BODY
    every_phase_is_harmless
    [ -f "${STATE}/100.json" ]
}

@test "never blocks: python3 hangs, and is killed at the timeout" {
    stub python3 <<'BODY'
sleep 37.31
BODY
    SECONDS=0
    every_phase_is_harmless
    [ "$SECONDS" -lt 12 ]
    [ -f "${STATE}/100.json" ]
    run pgrep -f 'sleep 37.31'
    [ "$status" -ne 0 ]
}

@test "never blocks: python3 prints more than the output cap" {
    stub python3 <<'BODY'
head -c 3000000 /dev/zero | tr '\0' 'a'
BODY
    every_phase_is_harmless
    [ -f "${STATE}/100.json" ]
}

@test "never blocks: python3 prints something that is not JSON" {
    stub python3 <<'BODY'
echo '{"data": [1, 2'
BODY
    every_phase_is_harmless
    grep -q '"fleet_id": ""' "${STATE}/100.json"
}

@test "never blocks: the monitor fails" {
    stub_real_python
    cat > "${ROOT}/usr/local/bin/lamboot-monitor.py" <<'BODY'
#!/bin/bash
exit 3
BODY
    every_phase_is_harmless
    grep -q 'VM 100 (post-stop): FAILED' "$LOG"
    [ -f "${STATE}/100.json" ]
}

@test "never blocks: the monitor hangs, and is killed at the timeout" {
    stub_real_python
    cat > "${ROOT}/usr/local/bin/lamboot-monitor.py" <<'BODY'
#!/bin/bash
sleep 37.32
BODY
    SECONDS=0
    every_phase_is_harmless
    [ "$SECONDS" -lt 15 ]
    run pgrep -f 'sleep 37.32'
    [ "$status" -ne 0 ]
}

@test "never blocks: the monitor prints more than the output cap" {
    stub_real_python
    cat > "${ROOT}/usr/local/bin/lamboot-monitor.py" <<'BODY'
#!/bin/bash
head -c 3000000 /dev/zero | tr '\0' 'a'
BODY
    every_phase_is_harmless
    [ ! -e "${ROOT}/var/log/lamboot/fleet.jsonl" ] || [ "$(stat -c %s "${ROOT}/var/log/lamboot/fleet.jsonl")" -lt 2000000 ]
}

@test "never blocks: a monitor that isn't executable is skipped" {
    stub_real_python
    chmod 644 "${ROOT}/usr/local/bin/lamboot-monitor.py"
    every_phase_is_harmless
}

@test "never blocks: no monitor at all" {
    stub_real_python
    rm "${ROOT}/usr/local/bin/lamboot-monitor.py"
    every_phase_is_harmless
}

@test "never blocks: a world-writable monitor is not run" {
    stub_real_python
    chmod 777 "${ROOT}/usr/local/bin/lamboot-monitor.py"
    every_phase_is_harmless
    run ! grep -q '^monitor ' "$CALLS"
    grep -q 'FAILED' "$LOG"
}

@test "never blocks: the fleet log can't be appended to" {
    stub_real_python
    mkdir "${ROOT}/var/log/lamboot/fleet.jsonl"
    every_phase_is_harmless
}

@test "never blocks: the hook calls no qm, pvesh or virt-fw-vars" {
    stub_real_python
    stub qm <<'BODY'
exit 1
BODY
    stub pvesh <<'BODY'
exit 1
BODY
    stub virt-fw-vars <<'BODY'
exit 1
BODY
    every_phase_is_harmless
    run ! grep -E '^(qm|pvesh|virt-fw-vars) ' "$CALLS"
}

# ===========================================================================
# Input: the VM config, fleet.toml, and the arguments
# ===========================================================================

@test "never blocks: a VM config of binary garbage" {
    stub_real_python
    head -c 200000 /dev/urandom > "${ROOT}/etc/pve/qemu-server/100.conf"
    every_phase_is_harmless
}

@test "never blocks: a VM config with one enormous line" {
    stub_real_python
    { printf 'tags: '; head -c 5000000 /dev/zero | tr '\0' 'a'; echo; } > "${ROOT}/etc/pve/qemu-server/100.conf"
    every_phase_is_harmless
}

@test "never blocks: a directory where the VM config should be, or none" {
    stub_real_python
    rm "${ROOT}/etc/pve/qemu-server/100.conf"
    mkdir "${ROOT}/etc/pve/qemu-server/100.conf"
    every_phase_is_harmless
    rmdir "${ROOT}/etc/pve/qemu-server/100.conf"
    every_phase_is_harmless
}

@test "never blocks: an unreadable VM config" {
    stub_real_python
    chmod 000 "${ROOT}/etc/pve/qemu-server/100.conf"
    every_phase_is_harmless
}

@test "never blocks: a malformed or binary fleet.toml" {
    stub_real_python
    printf '[fleet\nid = \n' > "${ROOT}/etc/lamboot/fleet.toml"
    every_phase_is_harmless
    grep -q '"fleet_id": ""' "${STATE}/100.json"
    head -c 100000 /dev/urandom > "${ROOT}/etc/lamboot/fleet.toml"
    every_phase_is_harmless
}

@test "never blocks: fleet.toml values of the wrong type" {
    stub_real_python
    cat > "${ROOT}/etc/lamboot/fleet.toml" <<'TOML'
fleet = "not a table"
roles = 5
tags = { web = "not a list", db = [1, [2], { a = 1 }] }
hookscript = []
TOML
    every_phase_is_harmless
}

@test "never blocks: wrong or missing arguments" {
    local args
    for args in "" "100" "100 pre-start extra" "abc pre-start" "100 post-restart" "" "''"; do
        # shellcheck disable=SC2086
        run --separate-stderr perl "$HOOK" $args
        [ "$status" -eq 0 ]
        [ -z "$output" ]
        [ -z "$stderr" ]
    done
}

@test "never blocks: the log directory can't be written, nothing is printed" {
    stub_real_python
    chmod 555 "${ROOT}/var/log/lamboot"
    every_phase_is_harmless
    [ -f "${STATE}/100.json" ]
    grep -q '^logger ' "$CALLS"
}

@test "never blocks: a log directory that is a symlink is not followed" {
    stub_real_python
    rm -rf "${ROOT}/var/log/lamboot"
    mkdir "${ROOT}/elsewhere"
    ln -s "${ROOT}/elsewhere" "${ROOT}/var/log/lamboot"
    every_phase_is_harmless
    [ -z "$(ls -A "${ROOT}/elsewhere")" ]
}

@test "never blocks: no logger command" {
    stub_real_python
    rm "${ROOT}/bin/logger"
    chmod 555 "$STATE"
    every_phase_is_harmless
    grep -q 'FAILED' "$LOG"
}

@test "never blocks: a logger that hangs is abandoned after the timeout" {
    stub_real_python
    stub logger <<'BODY'
sleep 37.33
BODY
    chmod 555 "$STATE"
    SECONDS=0
    every_phase_is_harmless
    [ "$SECONDS" -lt 15 ]
    run pgrep -f 'sleep 37.33'
    [ "$status" -ne 0 ]
}

@test "never blocks: neither log can be written and there is no logger" {
    stub_real_python
    rm "${ROOT}/bin/logger"
    chmod 555 "${ROOT}/var/log/lamboot" "$STATE"
    every_phase_is_harmless
}

@test "never blocks: the whole thing with nothing installed at all" {
    rm -rf "$ROOT/bin" "${ROOT}/usr" "${ROOT}/etc"
    chmod 000 "$STATE" "${ROOT}/var/log/lamboot"
    every_phase_is_harmless
    chmod 755 "$STATE" "${ROOT}/var/log/lamboot"
}

# ===========================================================================
# Validation, injection, forging
# ===========================================================================

@test "validate: a VMID with shell syntax is refused and nothing runs" {
    stub_real_python
    local phase
    for phase in $PHASES; do
        run --separate-stderr perl "$HOOK" "100; touch ${ROOT}/pwned #" "$phase"
        [ "$status" -eq 0 ]
        [ -z "$output" ]
        [ -z "$stderr" ]
    done
    [ ! -e "${ROOT}/pwned" ]
    run ! grep -E '^(monitor|python3) ' "$CALLS"
    [ ! -e "${STATE}/100.json" ]
}

@test "validate: backticks, dollar, path traversal, leading zero and a trailing newline are refused" {
    stub_real_python
    local vmid
    for vmid in "\`touch ${ROOT}/pwned\`" "\$(touch ${ROOT}/pwned)" '../../etc/passwd' '0100' $'100\n' '-1' '1e3' '' ' 100' '1000000000'; do
        run --separate-stderr perl "$HOOK" "$vmid" post-stop
        [ "$status" -eq 0 ]
        [ -z "$output" ]
        [ -z "$stderr" ]
    done
    run ! grep -E '^monitor ' "$CALLS"
    [ ! -e "${ROOT}/pwned" ]
    [ -z "$(ls -A "$STATE")" ]
}

@test "validate: the phase is one of four words" {
    stub_real_python
    run_hook 100 "post-stop; touch ${ROOT}/pwned"
    [ "$status" -eq 0 ]
    run ! grep -E '^(monitor|python3) ' "$CALLS"
    run_hook 100 'POST-STOP'
    run ! grep -E '^monitor ' "$CALLS"
    [ ! -e "${ROOT}/pwned" ]
}

@test "validate: the monitor is called with a list, one argument per word" {
    stub_real_python
    run_hook 100 post-stop
    [ "$status" -eq 0 ]
    grep -qx 'monitor \[--vmid 100 --json\]' "$CALLS"
}

@test "validate: a newline in an argument can't forge a log line" {
    stub_real_python
    run_hook $'100\n[2026-01-01T00:00:00] VM 999 (pre-start): forged' pre-start
    [ "$status" -eq 0 ]
    run ! grep -q '^\[2026-01-01T00:00:00\] VM 999' "$LOG"
    [ -z "$(grep -v '^\[' "$LOG")" ]
}

@test "validate: a newline in the fleet id can't forge a log line" {
    stub_real_python
    cat > "${ROOT}/etc/lamboot/fleet.toml" <<'TOML'
[fleet]
id = "prod\n[2026-01-01T00:00:00] VM 999 (pre-start): forged\u001b[2J"
TOML
    run_hook 100 pre-start
    [ "$status" -eq 0 ]
    run ! grep -q '^\[2026-01-01T00:00:00\] VM 999' "$LOG"
    [ -z "$(grep -v '^\[' "$LOG")" ]
    run ! grep -q $'\033' "$LOG"
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert "forged" in d["fleet_id"]' "${STATE}/100.json"
}

@test "validate: control characters in tags are escaped in the JSON" {
    stub_real_python
    write_vm_conf 100 'name: web1' $'tags: a\x1bb;c\x07d'
    run_hook 100 pre-start
    [ "$status" -eq 0 ]
    python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "${STATE}/100.json"
}

# ===========================================================================
# What a successful run looks like
# ===========================================================================

@test "flex: pre-start writes valid JSON, mode 0644, atomically, and says so" {
    stub_real_python
    run_hook 100 pre-start
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ -z "$stderr" ]
    [ "$(stat -c %a "${STATE}/100.json")" = 644 ]
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["vmid"]=="100" and d["role"]=="web", d' "${STATE}/100.json"
    no_temp_files_left
    grep -q 'Refreshed .*100.json (fleet=prod-eu role=web)' "$LOG"
    [ "$(failure_lines "$LOG")" -eq 0 ]
    run ! grep -q '^logger ' "$CALLS"
}

@test "flex: the monitor's output is appended to the fleet log at pre-start and post-stop" {
    stub_real_python
    run_hook 100 pre-start
    run_hook 100 post-stop
    [ "$(wc -l < "${ROOT}/var/log/lamboot/fleet.jsonl")" -eq 2 ]
    grep -q 'Boot health captured' "$LOG"
}

@test "flex: a non-ASCII fleet id comes out as the same UTF-8 text" {
    stub_real_python
    printf '[fleet]\nid = "caf\xc3\xa9-\xe2\x82\xac"\n' > "${ROOT}/etc/lamboot/fleet.toml"
    run_hook 100 pre-start
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8")); assert d["fleet_id"]=="caf\u00e9-\u20ac", d' "${STATE}/100.json"
}

@test "flex: only the current section of the VM config counts (pending and snapshot values are ignored)" {
    stub_real_python
    write_vm_conf 100 'name: web1' 'tags: frontend;prod' '' '[PENDING]' 'tags: db' '' '[snap1]' 'name: oldname' 'tags: db'
    run_hook 100 pre-start
    grep -q '"role": "web"' "${STATE}/100.json"
    grep -q '"tags_at_setup": \["frontend","prod"\]' "${STATE}/100.json"
}

@test "flex: a note that mentions tags doesn't set them" {
    stub_real_python
    write_vm_conf 100 '#tags: db' 'name: web1' 'tags: frontend'
    run_hook 100 pre-start
    grep -q '"role": "web"' "${STATE}/100.json"
}

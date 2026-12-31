#!/usr/bin/env bats
# What the monitor prints. --json is one line of JSON that any strict reader
# accepts; no VM name, tag, note or variable can forge a line or drive a
# terminal.

load monitor_helper

setup() {
    monitor_setup
}

@test "--json is exactly one line, and fleet.jsonl can append it as one record" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    add_efidisk 101 "${GOOD_VARS[@]}"
    run_monitor --json
    [ "$(printf '%s\n' "$output" | wc -l)" -eq 1 ]
    [ "$(json_field "$output" 'len(d)')" = 2 ]
}

@test "the JSON is pure ASCII (so valid UTF-8) whatever the variables and names hold" {
    # A last entry that isn't UTF-8 (0xff 0xfe), then a name with a non-ASCII letter and a control byte.
    add_efidisk 100 LamBootState=02 LamBootCrashCount=00 LamBootSuccessSeen=01 LamBootLastEntry=41ff42fe43c3a9
    add_vm 100 "bios: ovmf" "$(printf 'name: caf\xc3\xa9\x1b[2J')" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    run_monitor --json
    printf '%s' "$output" | LC_ALL=C grep -qv '[^ -~]'
    printf '%s' "$output" | python3 -I -c 'import sys,json; raw=sys.stdin.buffer.read(); raw.decode("utf-8"); json.loads(raw)'
    [ "$(json_field "$output" 'd[0]["last_entry"]' | python3 -I -c 'import sys; print("\ufffd" in sys.stdin.read())')" = True ]
}

@test "an escape sequence in a name never reaches the terminal, in the table or on stderr" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=0a LamBootSuccessSeen=01
    add_vm 100 "bios: ovmf" "$(printf 'name: x\x1b]0;pwned\x07\x1b[2Jy')" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    run_monitor
    ! printf '%s%s' "$output" "$stderr" | grep -q "$(printf '\033')"
    ! printf '%s%s' "$output" "$stderr" | grep -q "$(printf '\007')"
    [[ "$output" == *"CRIT"* ]]
}

@test "a carriage return or U+2028 in a name can't forge a log line on stderr" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=0a LamBootSuccessSeen=01
    add_vm 100 "bios: ovmf" "$(printf 'name: a\r\xe2\x80\xa8lamboot-monitor: VM 999 (forged) healthy -> critical')" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    run_monitor
    [ "$(printf '%s\n' "$stderr" | grep -c '^lamboot-monitor:')" -eq "$(printf '%s\n' "$stderr" | grep -c .)" ]
    [ "$(printf '%s\n' "$stderr" | grep -c 'VM 999')" -le 1 ]
    ! printf '%s' "$stderr" | grep -q "$(printf '\r')"
}

@test "a name is shortened to 64 characters" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    add_vm 100 "bios: ovmf" "name: $(printf 'n%.0s' $(seq 300))" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    run_monitor --json
    [ "$(json_field "$output" 'len(d[0]["name"])')" -le 64 ]
}

@test "--log-path appends the same line to a file the monitor trusts" {
    mkdir "$ROOT/logs"
    chmod 0755 "$ROOT/logs"
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --json --log-path "$ROOT/logs/fleet.jsonl"
    [ "$(cat "$ROOT/logs/fleet.jsonl")" = "$output" ]
    [ "$(stat -c %a "$ROOT/logs/fleet.jsonl")" = 640 ]
}

@test "--log-path refuses a symlink in its place and a directory others can write" {
    mkdir "$ROOT/logs"
    chmod 0755 "$ROOT/logs"
    : > "$ROOT/target"
    ln -s "$ROOT/target" "$ROOT/logs/fleet.jsonl"
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --json --log-path "$ROOT/logs/fleet.jsonl"
    [ ! -s "$ROOT/target" ]
    chmod 0777 "$ROOT/logs"
    rm "$ROOT/logs/fleet.jsonl"
    run_monitor --json --log-path "$ROOT/logs/fleet.jsonl"
    [ ! -e "$ROOT/logs/fleet.jsonl" ]
    [[ "$stderr" == *"closed to others"* ]]
}

@test "[monitor].log_path in fleet.toml is honored" {
    mkdir "$ROOT/logs"
    chmod 0755 "$ROOT/logs"
    printf '[monitor]\nlog_path = "%s/logs/f.jsonl"\n' "$ROOT" > "$ROOT/etc/lamboot/fleet.toml"
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --json
    [ -s "$ROOT/logs/f.jsonl" ]
}

@test "an http webhook is refused with exit 2" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --json --alert-webhook http://example.invalid/x
    [ "$status" -eq 2 ]
}

@test "--help documents every flag the monitor reads" {
    run_monitor --help
    for f in --json --threshold --alert-webhook --alert-auth-file --log-path --vmid --fleet-config --parser; do
        [[ "$output" == *"$f"* ]]
    done
}

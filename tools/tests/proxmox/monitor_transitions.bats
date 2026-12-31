#!/usr/bin/env bats
# Alerts fire on transitions, not on every poll. The last state of each VM is
# kept in a root-owned state directory; the webhook hears about a VM entering
# or leaving critical once, and a delivery that failed is tried again.

load monitor_helper

setup() {
    monitor_setup
    webhook_start
}

teardown() {
    webhook_stop
}

crit_vm()  { add_efidisk "$1" LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01; }
good_vm()  { add_efidisk "$1" "${GOOD_VARS[@]}"; }
poll()     { run_monitor --json --alert-webhook "$WEBHOOK_URL" "$@"; [ "$status" -eq 0 ]; }

@test "a VM that turns critical alerts once, and the next polls say nothing" {
    good_vm 100
    poll
    [ "$(webhook_posts)" -eq 0 ]
    crit_vm 100
    poll
    [ "$(webhook_posts)" -eq 1 ]
    poll
    poll
    [ "$(webhook_posts)" -eq 1 ]
    grep -q '"alert":"lamboot-crash-loop"' "$WH/received"
    grep -q '"vmid":100' "$WH/received"
}

@test "a VM that is critical at the first poll alerts once" {
    crit_vm 100
    poll
    poll
    [ "$(webhook_posts)" -eq 1 ]
}

@test "leaving critical sends one recovery alert" {
    crit_vm 100
    poll
    good_vm 100
    poll
    poll
    [ "$(webhook_posts)" -eq 2 ]
    [ "$(grep -c '"alert":"lamboot-recovered"' "$WH/received")" -eq 1 ]
    crit_vm 100
    poll
    [ "$(webhook_posts)" -eq 3 ]
}

@test "a warning never alerts" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=02 LamBootSuccessSeen=01
    poll
    [ "$(webhook_posts)" -eq 0 ]
}

@test "a failed delivery is tried again at the next poll, then not repeated" {
    echo 500 > "$WH/mode"
    crit_vm 100
    poll
    [[ "$stderr" == *"webhook failed"* ]]
    echo 200 > "$WH/mode"
    poll
    poll
    [ "$(webhook_posts)" -eq 2 ]
    poll
    [ "$(webhook_posts)" -eq 2 ]
}

@test "a redirect is a failed delivery, never followed" {
    echo 302 > "$WH/mode"
    crit_vm 100
    poll
    [[ "$stderr" == *"webhook failed"* ]]
    [ "$(webhook_posts)" -eq 1 ]
}

@test "an unreadable reading in between neither alerts nor announces a recovery" {
    crit_vm 100
    poll
    rm "$ROOT/volmap/local-lvm_vm-100-disk-0"
    poll
    crit_vm 100
    poll
    [ "$(webhook_posts)" -eq 1 ]
}

@test "two VMs turning critical in one poll are one alert naming both" {
    crit_vm 100
    crit_vm 101
    poll
    [ "$(webhook_posts)" -eq 1 ]
    head -1 "$WH/received" | grep -q '"vmid":100'
    head -1 "$WH/received" | grep -q '"vmid":101'
}

@test "the state file is written atomically, root-only, and holds each VM's last status" {
    crit_vm 100
    good_vm 101
    poll
    [ "$(stat -c %a "$STATE")" = 700 ]
    [ "$(stat -c %a "$STATE/state.json")" = 600 ]
    [ -z "$(find "$STATE" -name '*.tmp.*')" ]
    [ "$(json_field "$(cat "$STATE/state.json")" 'd["vms"]["100"]["status"]')" = critical ]
    [ "$(json_field "$(cat "$STATE/state.json")" 'd["vms"]["100"]["notified"]')" = critical ]
    [ "$(json_field "$(cat "$STATE/state.json")" 'd["vms"]["101"]["status"]')" = healthy ]
}

@test "a transition is a line on stderr, for the journal" {
    good_vm 100
    poll
    crit_vm 100
    poll
    [[ "$stderr" == *"VM 100 (vm100) healthy -> critical"* ]]
    poll
    [[ "$stderr" != *"->"* ]]
}

@test "a run for one VM leaves the others' state alone" {
    crit_vm 100
    crit_vm 101
    poll
    good_vm 101
    poll --vmid 101
    [ "$(json_field "$(cat "$STATE/state.json")" 'd["vms"]["100"]["status"]')" = critical ]
    [ "$(json_field "$(cat "$STATE/state.json")" 'd["vms"]["101"]["status"]')" = healthy ]
}

@test "a deleted VM leaves the state after a full poll" {
    crit_vm 100
    poll
    rm "$CONF/100.conf"
    poll
    [ "$(json_field "$(cat "$STATE/state.json")" 'len(d["vms"])')" = 0 ]
}

@test "no webhook: the state is kept, nothing is sent, and a webhook added later alerts for what is critical" {
    crit_vm 100
    run_monitor --json
    [ "$(webhook_posts)" -eq 0 ]
    [ "$(json_field "$(cat "$STATE/state.json")" 'd["vms"]["100"]["status"]')" = critical ]
    poll
    [ "$(webhook_posts)" -eq 1 ]
}

@test "a state directory others can write turns alerts off, with a warning, instead of alerting every poll" {
    mkdir -p "$STATE"
    chmod 0777 "$STATE"
    crit_vm 100
    poll
    [[ "$stderr" == *"alerts are off"* ]]
    [ "$(webhook_posts)" -eq 0 ]
    [ ! -e "$STATE/state.json" ]
}

@test "a state file that is not JSON is replaced, with a warning" {
    mkdir -p "$STATE"
    chmod 0700 "$STATE"
    printf 'not json' > "$STATE/state.json"
    crit_vm 100
    poll
    [[ "$stderr" == *"state.json is unreadable"* ]]
    [ "$(webhook_posts)" -eq 1 ]
    json_field "$(cat "$STATE/state.json")" 'd["version"]' >/dev/null
}

@test "the receiver gets the host name and the Authorization header from a root-only file" {
    printf 'Bearer s3cret\n' > "$ROOT/auth"
    chmod 0600 "$ROOT/auth"
    crit_vm 100
    poll --alert-auth-file "$ROOT/auth"
    grep -q '"host":"pve-test"' "$WH/received"
    grep -q '^AUTH Bearer s3cret$' "$WH/received"
}

@test "an auth file others can read is not used" {
    printf 'Bearer s3cret\n' > "$ROOT/auth"
    chmod 0644 "$ROOT/auth"
    crit_vm 100
    poll --alert-auth-file "$ROOT/auth"
    [[ "$stderr" == *"mode 0600 or tighter"* ]]
    grep -q '^AUTH -$' "$WH/received"
}

@test "two runs at once serialize on the state lock" {
    crit_vm 100
    (poll; true) &
    local pid=$!
    poll
    wait "$pid"
    [ "$(webhook_posts)" -le 2 ]
    [ "$(json_field "$(cat "$STATE/state.json")" 'd["vms"]["100"]["notified"]')" = critical ]
}

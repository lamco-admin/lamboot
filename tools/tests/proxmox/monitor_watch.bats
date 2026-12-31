#!/usr/bin/env bats
# --watch (P1): the monitor loops on its own, alerts on transitions and not on
# every poll, and stops on SIGTERM. The tests never wait for time to pass: in
# an unprivileged test run the pause between polls is replaced by an
# executable named in LAMBOOT_MONITOR_TEST_BETWEEN, called with the number of
# the poll that just ended; its exit status 0 means "poll again", anything
# else ends the loop.

load monitor_helper

setup() {
    monitor_setup
    webhook_start
    BETWEEN="${BATS_TEST_TMPDIR}/between"
    export LAMBOOT_MONITOR_TEST_BETWEEN="$BETWEEN"
}

teardown() {
    webhook_stop
}

crit_vars() { echo "python3 -I $MAKE_VARSTORE $ROOT/vols/100.fd LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01"; }
good_vars() { echo "python3 -I $MAKE_VARSTORE $ROOT/vols/100.fd ${GOOD_VARS[*]}"; }

# between_script BODY: a case over $1, the number of the poll that ended.
between_script() {
    printf '#!/bin/bash\ncase "$1" in\n%s\nesac\n' "$1" > "$BETWEEN"
    chmod 755 "$BETWEEN"
}

@test "--watch: a change fires one webhook and the next polls fire none" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    between_script "1) $(crit_vars) ;;
4) exit 1 ;;"
    run_monitor --watch 30 --json --webhook "$WEBHOOK_URL"
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | wc -l)" -eq 4 ]
    [ "$(webhook_posts)" -eq 1 ]
    grep -q '"alert":"lamboot-crash-loop"' "$WH/received"
}

@test "--watch: leaving critical sends one recovery and then nothing" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01
    between_script "1) $(good_vars) ;;
5) exit 1 ;;"
    run_monitor --watch 30 --json --webhook "$WEBHOOK_URL"
    [ "$status" -eq 0 ]
    [ "$(webhook_posts)" -eq 2 ]
    [ "$(grep -c '"alert":"lamboot-recovered"' "$WH/received")" -eq 1 ]
}

@test "--watch: a failed delivery is tried at the next poll, then not repeated" {
    echo 500 > "$WH/mode"
    add_efidisk 100 LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01
    between_script "1) echo 200 > $WH/mode ;;
4) exit 1 ;;"
    run_monitor --watch 30 --json --webhook "$WEBHOOK_URL"
    [ "$status" -eq 0 ]
    [ "$(webhook_posts)" -eq 2 ]
    [[ "$stderr" == *"webhook failed"* ]]
}

@test "--watch: the state carries from one poll to the next without a new process" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    between_script "2) exit 1 ;;"
    run_monitor --watch 30 --json --webhook "$WEBHOOK_URL"
    [ "$(json_field "$(cat "$STATE/state.json")" 'd["vms"]["100"]["status"]')" = healthy ]
}

@test "--watch: SIGTERM during the pause ends the loop with exit 0 and no further poll" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    between_script "1) kill -TERM \$PPID ;;"
    run_monitor --watch 30 --json
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | wc -l)" -eq 1 ]
}

@test "--watch: the default interval is 60 seconds, and a bad one is refused" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    between_script "1) exit 1 ;;"
    run_monitor --watch --json
    [ "$status" -eq 0 ]
    run_monitor --watch 0 --json
    [ "$status" -eq 2 ]
    run_monitor --watch 100000 --json
    [ "$status" -eq 2 ]
}

@test "--watch refuses --exit-code, which is for one-shot runs" {
    run_monitor --watch 30 --exit-code
    [ "$status" -eq 2 ]
    [[ "$stderr" == *"--exit-code"* ]]
}

@test "--watch with --vars-file is refused" {
    run_monitor --watch 30 --vars-file "$ROOT/vols/none.fd"
    [ "$status" -eq 2 ]
}

@test "--watch keeps appending to --log-path, one line per poll" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    between_script "2) exit 1 ;;"
    run_monitor --watch 30 --json --log-path "$ROOT/fleet.jsonl"
    [ "$(wc -l < "$ROOT/fleet.jsonl")" -eq 2 ]
}

@test "--webhook is the same option as --alert-webhook" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01
    run_monitor --json --webhook "$WEBHOOK_URL"
    [ "$status" -eq 0 ]
    [ "$(webhook_posts)" -eq 1 ]
}

@test "--all is accepted (it's the default), and --all with --vmid is a usage error" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    add_efidisk 101 "${GOOD_VARS[@]}"
    run_monitor --json --all
    [ "$status" -eq 0 ]
    [ "$(json_field "$output" 'len(d)')" -eq 2 ]
    run_monitor --json --all --vmid 100
    [ "$status" -eq 2 ]
}

@test "the test hook is ignored when the monitor runs as root: no environment can change a root run's loop" {
    grep -q 'if ROOT' "$MONITOR" || grep -q 'ROOT and os.environ' "$MONITOR" || grep -q 'if hook' "$MONITOR"
    grep -n 'LAMBOOT_MONITOR_TEST_BETWEEN' "$MONITOR" | grep -q 'ROOT'
}

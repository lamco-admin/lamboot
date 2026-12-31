#!/usr/bin/env bats
# --format prom (P10): the Prometheus text exposition format, for node_exporter's
# textfile collector. The tool sends nothing; --output writes the file in one
# rename so the collector never reads half of it. prom_parse.py is a strict
# parser of the format, so these tests fail on anything a scraper would reject.

load monitor_helper

setup() { monitor_setup; PROM="${BATS_TEST_DIRNAME}/prom_parse.py"; }

parse() { printf '%s\n' "$output" > "$BATS_TEST_TMPDIR/out.prom"; python3 -I "$PROM" "$BATS_TEST_TMPDIR/out.prom"; }

@test "the output parses as the text exposition format" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    add_efidisk 101 LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01
    run_monitor --format prom
    [ "$status" -eq 0 ]
    run parse
    [ "$status" -eq 0 ]
}

@test "each VM has its health, state, counter and success flag" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    add_efidisk 101 LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01
    run_monitor --format prom
    run parse
    [[ "$output" == *'lamboot_vm_health{name=vm100,vmid=100} 0'* ]]
    [[ "$output" == *'lamboot_vm_health{name=vm101,vmid=101} 2'* ]]
    [[ "$output" == *'lamboot_vm_crash_count{name=vm101,vmid=101} 5'* ]]
    [[ "$output" == *'lamboot_vm_state{name=vm100,vmid=100} 2'* ]]
    [[ "$output" == *'lamboot_vm_success_seen{name=vm100,vmid=100} 1'* ]]
}

@test "every status has a count, zero included" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --format prom
    run parse
    [[ "$output" == *'lamboot_vms{status=healthy} 1'* ]]
    [[ "$output" == *'lamboot_vms{status=critical} 0'* ]]
    [[ "$output" == *'lamboot_vms{status=unreadable} 0'* ]]
}

@test "no VM gives the counts and the run time and still parses" {
    run_monitor --format prom
    [ "$status" -eq 0 ]
    run parse
    [ "$status" -eq 0 ]
    [[ "$output" == *'lamboot_vms{status=healthy} 0'* ]]
    [[ "$output" == *'lamboot_monitor_last_run_timestamp_seconds{} '* ]]
}

@test "an unreadable volume has a health of 4 and no counter" {
    add_vm 100 "bios: ovmf" "name: gone" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    run_monitor --format prom
    run parse
    [[ "$output" == *'lamboot_vm_health{name=gone,vmid=100} 4'* ]]
    [[ "$output" != *lamboot_vm_crash_count* ]]
}

@test "a name with a quote, a backslash or a newline is escaped, and the file still parses" {
    add_vm 100 "bios: ovmf" 'name: a"b\c' "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    run_monitor --format prom
    run parse
    [ "$status" -eq 0 ]
}

@test "--output writes the file whole, with mode 0644, and prints nothing" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --format prom --output "$ROOT/lamboot.prom"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(stat -c %a "$ROOT/lamboot.prom")" = 644 ]
    python3 -I "$PROM" "$ROOT/lamboot.prom" >/dev/null
    [ -z "$(ls "$ROOT" | grep -F '.tmp')" ]
}

@test "--output replaces the file by rename, so a reader never sees half of it" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    echo old > "$ROOT/lamboot.prom"
    ino_before=$(stat -c %i "$ROOT/lamboot.prom")
    run_monitor --format prom --output "$ROOT/lamboot.prom"
    [ "$(stat -c %i "$ROOT/lamboot.prom")" != "$ino_before" ]
}

@test "--format json is --json, and --format table is the table" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --format json
    [ "$(json_field "$output" 'd[0]["vmid"]')" -eq 100 ]
    run_monitor --format table
    [[ "$output" == *"Status"* ]]
    run_monitor --format xml
    [ "$status" -eq 2 ]
}

@test "--watch --format prom --output rewrites the file at each poll" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    printf '#!/bin/bash\n[ "$1" = 1 ] && python3 -I %s %s/vols/100.fd LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01\n[ "$1" -lt 2 ]\n' "$MAKE_VARSTORE" "$ROOT" > "$BATS_TEST_TMPDIR/between"
    chmod 755 "$BATS_TEST_TMPDIR/between"
    LAMBOOT_MONITOR_TEST_BETWEEN="$BATS_TEST_TMPDIR/between" run_monitor --watch 30 --format prom --output "$ROOT/lamboot.prom"
    [ "$status" -eq 0 ]
    grep -q 'lamboot_vm_health{vmid="100",name="vm100"} 2' "$ROOT/lamboot.prom"
}

@test "the metrics are named the way the Prometheus naming guide asks (no _total on a gauge, a unit suffix)" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --format prom
    ! printf '%s' "$output" | grep -E '^# TYPE [a-z_]+_total gauge'
    printf '%s' "$output" | grep -q '^# TYPE lamboot_monitor_last_run_timestamp_seconds gauge'
}

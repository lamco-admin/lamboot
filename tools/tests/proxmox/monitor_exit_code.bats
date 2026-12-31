#!/usr/bin/env bats
# --exit-code (P1, finding T3-22): 0 when every VM is healthy (or none has
# LamBoot), 1 when the worst is a warning or an unknown, 2 when one is critical
# or its volume can't be read. Without the flag the exit status is 0 as before.

load monitor_helper

setup() { monitor_setup; }

@test "without --exit-code a critical VM still exits 0" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01
    run_monitor --json
    [ "$status" -eq 0 ]
}

@test "--exit-code: all healthy is 0" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    add_efidisk 101 "${GOOD_VARS[@]}"
    run_monitor --json --exit-code
    [ "$status" -eq 0 ]
}

@test "--exit-code: no LamBoot VM is 0" {
    run_monitor --json --exit-code
    [ "$status" -eq 0 ]
    [ "$output" = "[]" ]
}

@test "--exit-code: a warning is 1" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    add_efidisk 101 LamBootState=01 LamBootCrashCount=02 LamBootSuccessSeen=01
    run_monitor --json --exit-code
    [ "$status" -eq 1 ]
}

@test "--exit-code: unknown is 1" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=05
    run_monitor --json --exit-code
    [ "$(json_field "$output" 'd[0]["status"]')" = unknown ]
    [ "$status" -eq 1 ]
}

@test "--exit-code: a crash loop is 2, even next to healthy VMs" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    add_efidisk 101 LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01
    run_monitor --json --exit-code
    [ "$status" -eq 2 ]
}

@test "--exit-code: an unreadable volume is 2" {
    add_vm 100 "bios: ovmf" "name: gone" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    run_monitor --json --exit-code
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
    [ "$status" -eq 2 ]
}

@test "--exit-code: the output is the same as without it" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01
    run_monitor --json
    plain="$output"
    run_monitor --json --exit-code
    [ "$output" = "$plain" ]
}

@test "--exit-code with --threshold: the counter is judged against it" {
    add_efidisk 100 LamBootState=01 LamBootCrashCount=02 LamBootSuccessSeen=01
    run_monitor --json --exit-code --threshold 2
    [ "$status" -eq 2 ]
}

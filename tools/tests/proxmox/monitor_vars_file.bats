#!/usr/bin/env bats
# --vars-file FILE (P2): decode the LamBoot variables from a VARS file that
# isn't a VM's efidisk (a backup, an exported store). The same decoder reads it.

load monitor_helper

setup() { monitor_setup; }

@test "a store built with LamBoot variables decodes to the right state" {
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/export.fd" "${GOOD_VARS[@]}"
    run_monitor --json --vars-file "$ROOT/vols/export.fd"
    [ "$status" -eq 0 ]
    [ "$(json_field "$output" 'len(d)')" -eq 1 ]
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
    [ "$(json_field "$output" 'd[0]["state"]')" = BootedOK ]
    [ "$(json_field "$output" 'd[0]["last_entry"]')" = fed ]
    [ "$(json_field "$output" 'd[0]["vars_file"]')" = "$ROOT/vols/export.fd" ]
}

@test "a crashing store is critical, and --exit-code says so" {
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/export.fd" LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01
    run_monitor --json --exit-code --vars-file "$ROOT/vols/export.fd"
    [ "$(json_field "$output" 'd[0]["status"]')" = critical ]
    [ "$(json_field "$output" 'd[0]["crash_count"]')" -eq 5 ]
    [ "$status" -eq 2 ]
}

@test "the built-in reader gives the same answer" {
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/export.fd" "${GOOD_VARS[@]}"
    run_monitor --json --parser builtin --vars-file "$ROOT/vols/export.fd"
    [ "$(json_field "$output" 'd[0]["parser"]')" = builtin ]
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
}

@test "a store with no LamBoot variable is reported, not an empty list" {
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/other.fd" LamBootState=01:3f:other
    run_monitor --json --vars-file "$ROOT/vols/other.fd"
    [ "$status" -eq 0 ]
    [ "$(json_field "$output" 'd[0]["status"]')" = unknown ]
    [[ "$(json_field "$output" 'd[0]["reason"]')" == *"no LamBoot variables"* ]]
}

@test "a file that isn't a variable store is unreadable, with a reason" {
    head -c 4096 /dev/zero > "$ROOT/vols/zero.fd"
    run_monitor --json --vars-file "$ROOT/vols/zero.fd"
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
}

@test "a missing file is unreadable and nothing else is touched" {
    run_monitor --json --vars-file "$ROOT/vols/nothing.fd"
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
    [ ! -e "$STATE/state.json" ]
}

@test "no VM config, pvesm or state directory is used with --vars-file" {
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/export.fd" "${GOOD_VARS[@]}"
    rmdir "$ROOT/etc/pve/qemu-server"
    run_monitor --json --vars-file "$ROOT/vols/export.fd"
    [ "$status" -eq 0 ]
    ! grep -q '^pvesm' "$CALLS"
    [ ! -e "$STATE/state.json" ]
}

@test "--vars-file can't be combined with --vmid or --all" {
    run_monitor --json --vars-file "$ROOT/vols/x.fd" --vmid 100
    [ "$status" -eq 2 ]
    run_monitor --json --vars-file "$ROOT/vols/x.fd" --all
    [ "$status" -eq 2 ]
}

@test "the table shows the file's name" {
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/export.fd" "${GOOD_VARS[@]}"
    run_monitor --vars-file "$ROOT/vols/export.fd"
    [ "$status" -eq 0 ]
    [[ "$output" == *"export.fd"* ]]
}

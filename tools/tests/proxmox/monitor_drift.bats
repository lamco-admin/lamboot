#!/usr/bin/env bats
# The other transitions P1 lists: a VM that wasn't there, boot mode regressing
# from OVMF to SeaBIOS, and the OVMF firmware package changing version. Each
# fires one webhook, the poll after it fires none, and the first run only
# records a baseline.

load monitor_helper

setup() {
    monitor_setup
    webhook_start
    stub dpkg-query <<'BODY'
cat "$ROOT/dpkg-version" 2>/dev/null || exit 1
BODY
    echo 4.2025.05-2 > "$ROOT/dpkg-version"
}

teardown() { webhook_stop; }

poll() { run_monitor --json --webhook "$WEBHOOK_URL" "$@"; [ "$status" -eq 0 ]; }

@test "the first run records a baseline and says nothing" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    poll
    [ "$(webhook_posts)" -eq 0 ]
}

@test "a new VM fires one lamboot-vm-added, a BIOS one too" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    poll
    add_vm 200 "bios: seabios" "name: legacy"
    poll
    poll
    [ "$(webhook_posts)" -eq 1 ]
    grep -q '"alert":"lamboot-vm-added"' "$WH/received"
    grep -q '"vmid":200' "$WH/received"
}

@test "a VM going from OVMF to SeaBIOS fires one lamboot-boot-mode-regressed" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    poll
    add_vm 100 "bios: seabios" "name: vm100"
    poll
    poll
    [ "$(webhook_posts)" -eq 1 ]
    grep -q '"alert":"lamboot-boot-mode-regressed"' "$WH/received"
    grep -q '"vmid":100' "$WH/received"
}

@test "a new firmware package version fires one lamboot-ovmf-changed with both versions" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    poll
    echo 4.2025.05-3 > "$ROOT/dpkg-version"
    poll
    poll
    [ "$(webhook_posts)" -eq 1 ]
    grep -q '"alert":"lamboot-ovmf-changed"' "$WH/received"
    grep -q '"old":"4.2025.05-2"' "$WH/received"
    grep -q '"new":"4.2025.05-3"' "$WH/received"
}

@test "a failed delivery of a drift event is tried again, then not repeated" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    poll
    echo 500 > "$WH/mode"
    add_vm 200 "bios: seabios" "name: legacy"
    poll
    echo 200 > "$WH/mode"
    poll
    poll
    [ "$(webhook_posts)" -eq 2 ]
}

@test "without a webhook the drift is still recorded, so adding one later doesn't announce old news" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --json
    add_vm 200 "bios: seabios" "name: legacy"
    run_monitor --json
    poll
    [ "$(webhook_posts)" -eq 0 ]
}

@test "--vmid only looks at that VM, and leaves the others' record alone" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    poll
    add_vm 200 "bios: seabios" "name: legacy"
    poll --vmid 100
    [ "$(webhook_posts)" -eq 0 ]
    poll
    [ "$(webhook_posts)" -eq 1 ]
}

@test "--syslog writes the transition and the drift to the system log, through logger" {
    stub logger <<'BODY'
exit 0
BODY
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --json --syslog
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/100.fd" LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01
    run_monitor --json --syslog
    printf -v want 'logger [-t] [lamboot-monitor] [-p] [daemon.warning] [--] [%q]' 'VM 100 (vm100) healthy -> critical'
    grep -qxF "$want" "$CALLS"
}

@test "without --syslog logger is never run" {
    stub logger <<'BODY'
exit 0
BODY
    add_efidisk 100 "${GOOD_VARS[@]}"
    run_monitor --json
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/100.fd" LamBootState=01 LamBootCrashCount=05 LamBootSuccessSeen=01
    run_monitor --json
    ! grep -q '^logger' "$CALLS"
}

# A one-VM run is what the hookscript's post-stop does. It must not stand in for
# the fleet's baseline, or the first full scan reports every other VM as new.

@test "a one-VM run before the first full scan doesn't make the others new" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    add_vm 200 "bios: seabios" "name: legacy"
    poll --vmid 100
    poll
    [ "$(webhook_posts)" -eq 0 ]
}

@test "one-VM runs of two VMs before any full scan say nothing" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    add_efidisk 101 "${GOOD_VARS[@]}"
    poll --vmid 100
    poll --vmid 101
    [ "$(webhook_posts)" -eq 0 ]
}

@test "a VM added after the first full scan still alerts when one-VM runs came first" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    poll --vmid 100
    poll
    add_vm 200 "bios: seabios" "name: legacy"
    poll --vmid 100
    poll
    poll
    [ "$(webhook_posts)" -eq 1 ]
    grep -q '"vmid":200' "$WH/received"
}

@test "a VM leaving OVMF between one-VM runs alerts before any full scan" {
    add_efidisk 100 "${GOOD_VARS[@]}"
    poll --vmid 100
    add_vm 100 "bios: seabios" "name: vm100"
    poll --vmid 100
    [ "$(webhook_posts)" -eq 1 ]
    grep -q '"alert":"lamboot-boot-mode-regressed"' "$WH/received"
}

@test "a VM recorded as SeaBIOS that becomes OVMF and leaves it again alerts" {
    add_vm 100 "bios: seabios" "name: vm100"
    poll
    add_efidisk 100 "${GOOD_VARS[@]}"
    poll
    add_vm 100 "bios: seabios" "name: vm100"
    poll
    [ "$(webhook_posts)" -eq 1 ]
    grep -q '"alert":"lamboot-boot-mode-regressed"' "$WH/received"
}

#!/usr/bin/env bats
# How the monitor reads a VM's config (T3-09). A real config holds notes
# (`#` lines), a [PENDING] section and one section per snapshot; only the
# current settings, from the top, decide which volume a root process opens.

load monitor_helper

setup() {
    monitor_setup
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/good.fd" "${GOOD_VARS[@]}"
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/bad.fd" LamBootState=01 LamBootCrashCount=0a LamBootSuccessSeen=01
    add_volume "local-lvm:vm-100-disk-0" "$ROOT/vols/good.fd"
    add_volume "local-lvm:vm-101-disk-0" "$ROOT/vols/bad.fd"
}

@test "a note that says 'bios: ovmf' and names an efidisk doesn't make a SeaBIOS VM a LamBoot VM" {
    add_vm 102 "#bios: ovmf" "#efidisk0: local-lvm:vm-101-disk-0,size=4M" "bios: seabios" "name: bios-vm"
    run_monitor --json
    [ "$output" = "[]" ]
}

@test "a note can't supply the efidisk of an OVMF VM that has none" {
    add_vm 102 "#efidisk0: local-lvm:vm-101-disk-0,size=4M" "bios: ovmf" "name: no-efidisk"
    run_monitor --json
    [ "$output" = "[]" ]
    [ ! -s "$CALLS" ]
}

@test "a snapshot's efidisk0 line doesn't count for the VM (the case that showed another VM's state)" {
    add_vm 104 "bios: ovmf" "name: snapped" "" "[snap1]" "bios: ovmf" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    run_monitor --json
    [ "$output" = "[]" ]
    [ ! -s "$CALLS" ]
}

@test "a [PENDING] section doesn't change which volume is read" {
    add_vm 100 "bios: ovmf" "name: pend" "efidisk0: local-lvm:vm-100-disk-0,size=4M" "" "[PENDING]" "efidisk0: local-lvm:vm-101-disk-0,size=4M"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["vmid"]')" = 100 ]
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
    [[ "$(cat "$CALLS")" == *"vm-100-disk-0"* ]]
    [[ "$(cat "$CALLS")" != *"vm-101"* ]]
}

@test "the VM's own name comes from its name: line, not from a note or hostname:" {
    add_vm 100 "#name: from-a-note" "bios: ovmf" "hostname: not-the-name" "name: real-name" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["name"]')" = real-name ]
}

@test "a note holding U+2028 can't start a line of its own" {
    printf '#harmless\xe2\x80\xa8bios: ovmf\n#more\xe2\x80\xa8efidisk0: local-lvm:vm-101-disk-0,size=4M\nbios: seabios\nname: sneaky\n' > "$CONF/102.conf"
    run_monitor --json
    [ "$output" = "[]" ]
}

@test "a config that isn't valid UTF-8 is read and the name is cleaned" {
    printf 'bios: ovmf\nname: caf\xe9\nefidisk0: local-lvm:vm-100-disk-0,size=4M\n' > "$CONF/100.conf"
    run_monitor --json
    [ "$status" -eq 0 ]
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
}

@test "files in the config directory that aren't <vmid>.conf are ignored, with no traceback" {
    add_vm 100 "bios: ovmf" "name: ok" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    : > "$CONF/abc.conf"
    : > "$CONF/100.conf.bak"
    : > "$CONF/12.conf"
    run_monitor --json
    [ "$status" -eq 0 ]
    [[ "$stderr" != *Traceback* ]]
    [ "$(json_field "$output" 'len(d)')" = 1 ]
}

@test "a template is skipped" {
    add_vm 100 "bios: ovmf" "name: tmpl" "template: 1" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    run_monitor --json
    [ "$output" = "[]" ]
}

@test "--vmid reads one VM only, and never runs pvesm for the others" {
    add_vm 100 "bios: ovmf" "name: a" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    add_vm 101 "bios: ovmf" "name: b" "efidisk0: local-lvm:vm-101-disk-0,size=4M"
    run_monitor --json --vmid 101
    [ "$(json_field "$output" 'len(d)')" = 1 ]
    [ "$(json_field "$output" 'd[0]["vmid"]')" = 101 ]
    [[ "$(cat "$CALLS")" != *"vm-100-disk-0"* ]]
}

@test "not a Proxmox host: a message and exit 1" {
    rmdir "$CONF"/ 2>/dev/null || rm -rf "$CONF"
    run_monitor --json
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"Not a Proxmox host"* ]]
}

@test "the monitor never starts, stops or changes a VM: only pvesm path, virt-fw-vars and qemu-img are run" {
    add_vm 100 "bios: ovmf" "name: a" "efidisk0: local-lvm:vm-100-disk-0,size=4M"
    add_vm 101 "bios: ovmf" "name: b" "efidisk0: local-lvm:vm-101-disk-0,size=4M"
    for c in qm pvesh; do stub "$c" <<<'exit 0'; done
    run_monitor --json
    run_monitor
    ! grep -E '^(qm|pvesh) ' "$CALLS"
    ! grep -E '^pvesm \[(alloc|free|set|add|remove)' "$CALLS"
    grep -c '^pvesm \[path\]' "$CALLS"
}

@test "a node's config directory this user can't look into says requires root, not 'Not a Proxmox host' (LABR-01)" {
    add_vm 100 "bios: ovmf" "name: a"
    chmod 000 "$ROOT/etc/pve"
    run_monitor --json
    chmod 755 "$ROOT/etc/pve"
    [ "$status" -ne 0 ]
    [[ "$stderr" == *"can't read"*"run it as root"* ]]
    [[ "$stderr" != *"Not a Proxmox host"* ]]
    [[ "$stderr" != *"Traceback"* ]]
}

@test "a config directory that can be found but not listed is the same refusal, not a traceback" {
    chmod 000 "$CONF"
    run_monitor --json
    chmod 755 "$CONF"
    [ "$status" -ne 0 ]
    [[ "$stderr" == *"can't read"*"run it as root"* ]]
    [[ "$stderr" != *"Traceback"* ]]
}

@test "a node with no config directory at all still says it isn't a Proxmox host" {
    rmdir "$CONF"
    run_monitor --json
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"Not a Proxmox host"* ]]
}

@test "a fleet.toml this user can't read is said, not taken for an absent file" {
    printf '[monitor]\nthreshold = 5\n' > "$ROOT/etc/lamboot/fleet.toml"
    chmod 000 "$ROOT/etc/lamboot/fleet.toml"
    run_monitor --json
    chmod 644 "$ROOT/etc/lamboot/fleet.toml"
    [[ "$stderr" == *"fleet.toml"*"can't read"* || "$stderr" == *"fleet.toml"*"Permission"* ]]
}

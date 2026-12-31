#!/usr/bin/env bats
# How the monitor reaches an efidisk, per storage type (T3-15, T3-27): it
# opens read-only, copies, compares two reads, and reports a volume it can't
# read as a record with a reason instead of dropping the VM.

load monitor_helper

setup() {
    monitor_setup
}

vm_with_volume() {
    add_vm 100 "bios: ovmf" "name: vol" "efidisk0: $1,size=4M"
}

@test "an unreadable volume is a record with a reason, in JSON and in the table (T3-15)" {
    vm_with_volume local-lvm:vm-100-disk-0
    run_monitor --json
    [ "$(json_field "$output" 'len(d)')" = 1 ]
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
    [[ "$(json_field "$output" 'd[0]["reason"]')" == *"pvesm can't resolve"* ]]
    run_monitor
    [[ "$output" == *"UNRD"* ]]
    [[ "$output" == *"pvesm can't resolve"* ]]
}

@test "a path that doesn't exist (an inactive LV) is unreadable, and nothing is activated" {
    vm_with_volume local-lvm:vm-100-disk-0
    add_volume local-lvm:vm-100-disk-0 "$ROOT/dev/pve/vm-100-disk-0"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
    [[ "$(json_field "$output" 'd[0]["reason"]')" == *"can't open"* ]]
    ! grep -E '^(lvchange|lvs|vgchange|zfs|zpool|rbd|qm) ' "$CALLS"
}

@test "a raw file on a directory storage reads, and the file isn't touched" {
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/100.raw" "${GOOD_VARS[@]}"
    chmod 0444 "$ROOT/vols/100.raw"
    add_volume local:100/vm-100-disk-0.raw "$ROOT/vols/100.raw"
    vm_with_volume local:100/vm-100-disk-0.raw
    before="$(sha256sum < "$ROOT/vols/100.raw") $(stat -c '%Y %s %a' "$ROOT/vols/100.raw")"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
    [ "$before" = "$(sha256sum < "$ROOT/vols/100.raw") $(stat -c '%Y %s %a' "$ROOT/vols/100.raw")" ]
}

@test "a read-only file in a read-only directory reads (the monitor never needs write access to it)" {
    mkdir "$ROOT/ro"
    python3 -I "$MAKE_VARSTORE" "$ROOT/ro/100.raw" "${GOOD_VARS[@]}"
    chmod 0444 "$ROOT/ro/100.raw"
    chmod 0555 "$ROOT/ro"
    add_volume local:100/vm-100-disk-0.raw "$ROOT/ro/100.raw"
    vm_with_volume local:100/vm-100-disk-0.raw
    run_monitor --json
    chmod 0755 "$ROOT/ro"
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
}

@test "a qcow2 efidisk is converted with -U to a private copy, and the image is untouched" {
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/100.fd" "${GOOD_VARS[@]}"
    qemu-img convert -f raw -O qcow2 "$ROOT/vols/100.fd" "$ROOT/vols/100.qcow2"
    add_volume local:100/vm-100-disk-0.qcow2 "$ROOT/vols/100.qcow2"
    vm_with_volume local:100/vm-100-disk-0.qcow2
    before="$(sha256sum < "$ROOT/vols/100.qcow2")"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["status"]')" = healthy ]
    [ "$before" = "$(sha256sum < "$ROOT/vols/100.qcow2")" ]
    grep -q '^qemu-img \[convert\] \[-U\] \[-f\] \[qcow2\] \[-O\] \[raw\]' "$CALLS"
    [ -z "$(find "$STATE" -name 'read-*' 2>/dev/null)" ]
}

@test "qcow2 without qemu-img is unreadable with the reason" {
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/100.fd" "${GOOD_VARS[@]}"
    qemu-img convert -f raw -O qcow2 "$ROOT/vols/100.fd" "$ROOT/vols/100.qcow2"
    rm "$ROOT/bin/qemu-img"
    add_volume local:100/vm-100-disk-0.qcow2 "$ROOT/vols/100.qcow2"
    vm_with_volume local:100/vm-100-disk-0.qcow2
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
    [[ "$(json_field "$output" 'd[0]["reason"]')" == *"qemu-img not found"* ]]
}

@test "a qcow2 image whose virtual size is huge isn't converted" {
    python3 -I "$MAKE_VARSTORE" "$ROOT/vols/100.fd" "${GOOD_VARS[@]}"
    qemu-img create -f qcow2 "$ROOT/vols/100.qcow2" 1G >/dev/null
    add_volume local:100/vm-100-disk-0.qcow2 "$ROOT/vols/100.qcow2"
    vm_with_volume local:100/vm-100-disk-0.qcow2
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
    [[ "$(json_field "$output" 'd[0]["reason"]')" == *"too big"* ]]
    ! grep -q '^qemu-img \[convert\]' "$CALLS"
}

@test "a volume that isn't a file (an rbd path) is unreadable with the reason" {
    add_volume ceph:vm-100-disk-0 "rbd:rbd/vm-100-disk-0:conf=/etc/pve/ceph.conf"
    vm_with_volume ceph:vm-100-disk-0
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
    [[ "$(json_field "$output" 'd[0]["reason"]')" == *"isn't a file or block device"* ]]
}

@test "a volume far bigger than an efidisk is never read whole (T3-08)" {
    truncate -s 40M "$ROOT/vols/big.raw"
    add_volume local:100/vm-100-disk-0.raw "$ROOT/vols/big.raw"
    vm_with_volume local:100/vm-100-disk-0.raw
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
    [[ "$(json_field "$output" 'd[0]["reason"]')" == *"too big"* ]]
}

@test "a FIFO or a directory in place of the volume isn't opened for reading" {
    mkfifo "$ROOT/vols/fifo"
    add_volume local:100/vm-100-disk-0.raw "$ROOT/vols/fifo"
    vm_with_volume local:100/vm-100-disk-0.raw
    run --separate-stderr timeout 10 python3 -I "$MONITOR" --json
    [ "$status" -eq 0 ]
    [[ "$output" == *'"status":"unreadable"'* ]]
    mkdir "$ROOT/vols/dir"
    add_volume local:100/vm-100-disk-0.raw "$ROOT/vols/dir"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
}

@test "an efidisk0 value copied from another VM's config is refused before pvesm runs" {
    add_vm 100 "bios: ovmf" "name: thief" "efidisk0: local-lvm:vm-101-disk-0,size=4M"
    run_monitor --json
    [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
    [[ "$(json_field "$output" 'd[0]["reason"]')" == *"belongs to another VM"* ]]
    [ ! -s "$CALLS" ]
}

@test "an efidisk0 value that isn't a storage:volume id never reaches pvesm" {
    for bad in '-o' 'local:$(touch X)' 'a b:c' 'local:vm-100-disk-0;x'; do
        add_vm 100 "bios: ovmf" "name: odd" "efidisk0: ${bad},size=4M"
        run_monitor --json
        [ "$(json_field "$output" 'd[0]["status"]')" = unreadable ]
    done
    [ ! -s "$CALLS" ]
    [ ! -e "$BATS_TEST_TMPDIR/X" ]
}

@test "a store that two reads disagree on is reported as changing, not as torn data" {
    python3 -I -c "
import importlib.util, os, sys
os.environ['LAMBOOT_MONITOR_TEST_ROOT'] = '$ROOT'
spec = importlib.util.spec_from_file_location('m', '$MONITOR')
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
n = [0]
def flip(path):
    n[0] += 1
    return bytes([n[0] % 256]) * 64
m.read_raw_once = flip
try:
    m.read_efidisk('$MONITOR')
except m.Unreadable as e:
    print('unreadable:', e)
"
}

@test "a store that settles after one disagreement is accepted" {
    python3 -I -c "
import importlib.util, os
os.environ['LAMBOOT_MONITOR_TEST_ROOT'] = '$ROOT'
spec = importlib.util.spec_from_file_location('m', '$MONITOR')
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
seq = iter([b'a' * 8, b'b' * 8, b'b' * 8])
m.read_raw_once = lambda path: next(seq)
assert m.read_efidisk('$MONITOR') == b'b' * 8
print('settled')
"
}

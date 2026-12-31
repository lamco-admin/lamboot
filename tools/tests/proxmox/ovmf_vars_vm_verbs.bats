#!/usr/bin/env bats
#
# The per-VM verbs of build-ovmf-vars.sh (P7), which ships as lamboot-pve-ovmf-vars:
# list, export, import, apply and reset for one VM's efidisk. The page promises
# them ("list 102", "reset 102", "export 102 ./ovmf-102.fd") and the build form
# only made a file. They change a VM's NVRAM only while it is stopped, save the
# old content first, and never touch power. qm, pvesm and qemu-img are stubs in
# a directory the script is told about (honored only for a non-root run).

bats_require_minimum_version 1.5.0

BUILDER="${BUILDER_UNDER_TEST:-${BATS_TEST_DIRNAME}/../../build-ovmf-vars.sh}"
MAKE_VARSTORE="${BATS_TEST_DIRNAME}/make_varstore.py"

setup() {
    command -v virt-fw-vars >/dev/null 2>&1 || skip "virt-fw-vars not installed"
    W="${BATS_TEST_TMPDIR}/w"
    BIN="$W/bin"; VOLS="$W/vols"; CONF="$W/conf"; BACKUPS="$W/backups"; CALLS="$W/calls.log"
    mkdir -p "$BIN" "$VOLS" "$CONF" "$BACKUPS"
    chmod 755 "$W" "$BIN"
    : > "$CALLS"
    export LAMBOOT_OVMF_VARS_TEST_BIN="$BIN"
    for tool in qemu-img virt-fw-vars python3 dd cmp stat; do
        [ -x "$(command -v "$tool")" ] && ln -s "$(command -v "$tool")" "$BIN/$tool"
    done
    cat > "$BIN/qm" <<BODY
#!/bin/bash
{ printf 'qm'; printf ' [%s]' "\$@"; echo; } >> "$CALLS"
case "\$1" in
    status) echo "status: \$(cat "$W/state-\$2" 2>/dev/null || echo stopped)" ;;
    config) [ -f "$CONF/\$2.conf" ] && cat "$CONF/\$2.conf" || { echo "Configuration file 'nodes/pve/qemu-server/\$2.conf' does not exist" >&2; exit 2; } ;;
    set) CONF="$CONF" W="$W" "$W/set-handler" "\$@" ;;
    *) : > "$W/power_called"; exit 99 ;;
esac
BODY
    # What a real `qm set --efidisk0` does to the config: the old volume is
    # detached into the lowest free unusedN and the new one takes efidisk0.
    cat > "$W/set-handler" <<'BODY'
#!/bin/bash
[ "$3" = --efidisk0 ] || exit 0
[ -f "$W/set_fails" ] && exit 1
f="$CONF/$2.conf"
old=$(awk '/^efidisk0:/ { sub(/^efidisk0: */, ""); print; exit }' "$f")
oldvol=${old%%,*}
n=0; while grep -q "^unused$n:" "$f"; do n=$((n+1)); done
spec=$4; storage=${spec%%:*}
fmt=raw; [[ "$spec" == *format=qcow2* ]] && fmt=qcow2
{
    echo "efidisk0: $storage:vm-$2-disk-9.$fmt,${spec#*,},size=528K"
    [ -f "$W/no_unused" ] || echo "unused$n: $oldvol"
    grep -v '^efidisk0:' "$f"
} > "$f.new"
mv "$f.new" "$f"
exit 0
BODY
    chmod 755 "$W/set-handler"
    cat > "$BIN/pvesm" <<BODY
#!/bin/bash
{ printf 'pvesm'; printf ' [%s]' "\$@"; echo; } >> "$CALLS"
[ "\$1" = path ] && [ -f "$VOLS/\$(printf '%s' "\$2" | tr ':/' '__').path" ] && { cat "$VOLS/\$(printf '%s' "\$2" | tr ':/' '__').path"; exit 0; }
exit 255
BODY
    chmod 755 "$BIN/qm" "$BIN/pvesm"
    python3 -I "$MAKE_VARSTORE" "$W/a.fd" LamBootState=02 LamBootCrashCount=00 LamBootSuccessSeen=01
    python3 -I "$MAKE_VARSTORE" "$W/b.fd" LamBootState=01 LamBootCrashCount=04 LamBootSuccessSeen=01
}

# vm ID VARSFILE [EXTRA]: a stopped OVMF VM whose efidisk0 volume is a copy of VARSFILE.
vm() {
    local id="$1" src="$2"
    cp "$src" "$VOLS/vm-$id-disk-0.raw"
    printf '%s\n' "$VOLS/vm-$id-disk-0.raw" > "$VOLS/local-lvm_vm-$id-disk-0.path"
    printf '%s\n' "bios: ovmf" "name: vm$id" "efidisk0: local-lvm:vm-$id-disk-0,efitype=4m,pre-enrolled-keys=0,size=528K" ${3:+"$3"} > "$CONF/$id.conf"
}

run_tool() { run --separate-stderr bash "$BUILDER" "$@"; }

@test "the build form still works: a first word that isn't a verb is a certificate path" {
    run_tool help build
    [ "$status" -eq 0 ]
    [[ "$output" == *"--cert"* ]]
    run_tool --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"export"*"Copy a VM's efidisk to a file"* ]]
}

@test "list shows the efidisk, its type and size, the power state and the LamBoot variables" {
    vm 100 "$W/a.fd"
    run_tool list 100
    [ "$status" -eq 0 ]
    [[ "$output" == *"local-lvm:vm-100-disk-0"* ]]
    [[ "$output" == *"efitype=4m"* ]]
    [[ "$output" == *"stopped"* ]]
    [[ "$output" == *"LamBootState"* ]]
}

@test "list --json is one JSON object with the same facts" {
    vm 100 "$W/a.fd"
    run_tool list 100 --json
    [ "$status" -eq 0 ]
    printf '%s' "$output" | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
assert d["vmid"] == 100 and d["volume"] == "local-lvm:vm-100-disk-0" and d["efitype"] == "4m"
assert d["running"] is False and d["format"] == "raw" and d["size"] == 540672
assert "LamBootState" in d["lamboot_variables"]
assert d["lamboot_db_certificate"] in (True, False, None)
'
}

@test "list on a VM with no efidisk says so and exits 1" {
    printf 'bios: seabios\nname: legacy\n' > "$CONF/101.conf"
    run_tool list 101
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"no efidisk0"* ]]
}

@test "list on a VM that doesn't exist exits 1 without a traceback" {
    run_tool list 999
    [ "$status" -eq 1 ]
}

@test "export writes a byte-identical copy, mode 0600, and refuses to overwrite" {
    vm 100 "$W/a.fd"
    run_tool export 100 "$W/out.fd"
    [ "$status" -eq 0 ]
    cmp "$W/out.fd" "$VOLS/vm-100-disk-0.raw"
    [ "$(stat -c %a "$W/out.fd")" = 600 ]
    run_tool export 100 "$W/out.fd"
    [ "$status" -eq 1 ]
    run_tool export 100 "$W/out.fd" --force
    [ "$status" -eq 0 ]
}

@test "export works on a running VM, since it only reads" {
    vm 100 "$W/a.fd"
    echo running > "$W/state-100"
    run_tool export 100 "$W/out.fd"
    [ "$status" -eq 0 ]
    cmp "$W/out.fd" "$VOLS/vm-100-disk-0.raw"
}

@test "export then import is byte-identical" {
    vm 100 "$W/a.fd"
    run_tool export 100 "$W/saved.fd"
    cp "$W/b.fd" "$VOLS/vm-100-disk-0.raw"
    ! cmp -s "$W/saved.fd" "$VOLS/vm-100-disk-0.raw"
    run_tool import 100 "$W/saved.fd" --backup-dir "$BACKUPS"
    [ "$status" -eq 0 ]
    cmp "$W/saved.fd" "$VOLS/vm-100-disk-0.raw"
}

@test "import saves the old content first, byte for byte" {
    vm 100 "$W/b.fd"
    run_tool import 100 "$W/a.fd" --backup-dir "$BACKUPS"
    [ "$status" -eq 0 ]
    saved="$(ls "$BACKUPS"/ovmf-vars-100-*.fd)"
    cmp "$saved" "$W/b.fd"
    cmp "$VOLS/vm-100-disk-0.raw" "$W/a.fd"
}

@test "import into a running VM exits 4 and changes nothing" {
    vm 100 "$W/b.fd"
    echo running > "$W/state-100"
    run_tool import 100 "$W/a.fd" --backup-dir "$BACKUPS"
    [ "$status" -eq 4 ]
    cmp "$VOLS/vm-100-disk-0.raw" "$W/b.fd"
    [ -z "$(ls "$BACKUPS")" ]
}

@test "import of a file that isn't a variable store, or has the wrong size, is refused" {
    vm 100 "$W/b.fd"
    head -c 540672 /dev/zero > "$W/zero.fd"
    run_tool import 100 "$W/zero.fd" --backup-dir "$BACKUPS"
    [ "$status" -ne 0 ]
    head -c 1000 "$W/a.fd" > "$W/short.fd"
    run_tool import 100 "$W/short.fd" --backup-dir "$BACKUPS"
    [ "$status" -ne 0 ]
    cmp "$VOLS/vm-100-disk-0.raw" "$W/b.fd"
}

@test "import --dry-run says what it would do and changes nothing" {
    vm 100 "$W/b.fd"
    run_tool import 100 "$W/a.fd" --backup-dir "$BACKUPS" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"DRY-RUN"* ]]
    cmp "$VOLS/vm-100-disk-0.raw" "$W/b.fd"
    [ -z "$(ls "$BACKUPS")" ]
}

@test "apply takes the store from --vars, and says how to build one when there is none" {
    vm 100 "$W/b.fd"
    run_tool apply 100 --vars "$W/a.fd" --backup-dir "$BACKUPS"
    [ "$status" -eq 0 ]
    cmp "$VOLS/vm-100-disk-0.raw" "$W/a.fd"
    run_tool apply 100 --backup-dir "$BACKUPS"
    [ "$status" -eq 1 ]
    [[ "$stderr" == *"--cert"* ]]
}

@test "an efidisk that names another VM's volume is refused for every verb" {
    vm 100 "$W/a.fd"
    vm 101 "$W/b.fd"
    printf 'bios: ovmf\nefidisk0: local-lvm:vm-101-disk-0,efitype=4m\n' > "$CONF/100.conf"
    for verb in list "export 100 $W/x.fd" "import 100 $W/a.fd" "reset 100"; do
        # shellcheck disable=SC2086
        run_tool ${verb%% *} 100 ${verb#* 100}
        [ "$status" -ne 0 ]
    done
    [ ! -e "$W/x.fd" ]
}

@test "reset recreates the efidisk with the same storage and options, after saving the old one" {
    vm 100 "$W/b.fd"
    run_tool reset 100 --backup-dir "$BACKUPS"
    [ "$status" -eq 0 ]
    cmp "$(ls "$BACKUPS"/ovmf-vars-100-*.fd)" "$W/b.fd"
    grep -qxF 'qm [set] [100] [--efidisk0] [local-lvm:1,efitype=4m,pre-enrolled-keys=0,format=raw]' "$CALLS"
}

# LABQ-08: the message names the volume the tool detached, by reading the
# configuration before and after, not by guessing the first slot.
@test "reset names the unusedN slot that holds the old efidisk, with five other unused disks already there" {
    vm 100 "$W/b.fd"
    for i in 0 1 2 3 4; do echo "unused$i: local-lvm:vm-100-disk-$((i + 20))" >> "$CONF/100.conf"; done
    run_tool reset 100 --backup-dir "$BACKUPS"
    [ "$status" -eq 0 ]
    [[ "$output" == *"unused5"*"local-lvm:vm-100-disk-0"* ]]
    [[ "$output" == *"qm set 100 --delete unused5"* ]]
    [[ "$output" != *"--delete unused0"* && "$output" != *"--delete unused1"* ]]
    grep -qx 'unused5: local-lvm:vm-100-disk-0' "$CONF/100.conf"
}

@test "reset names the first slot when it is the free one" {
    vm 100 "$W/b.fd"
    run_tool reset 100 --backup-dir "$BACKUPS"
    [[ "$output" == *"qm set 100 --delete unused0"* ]]
}

@test "reset suggests no delete command when it can't tie the old volume to a slot" {
    vm 100 "$W/b.fd"
    echo "unused0: local-lvm:vm-100-disk-20" >> "$CONF/100.conf"
    : > "$W/no_unused"
    run_tool reset 100 --backup-dir "$BACKUPS"
    [ "$status" -eq 0 ]
    [[ "$output" != *"--delete"* ]]
    [[ "$output" == *"local-lvm:vm-100-disk-0"* && "$output" == *"qm config 100"* ]]
}

@test "reset ignores an unused slot in a snapshot or pending section when it looks for the old volume" {
    vm 100 "$W/b.fd"
    printf '\n[snap1]\nunused0: local-lvm:vm-100-disk-0\n' >> "$CONF/100.conf"
    run_tool reset 100 --backup-dir "$BACKUPS"
    [ "$status" -eq 0 ]
    # The stub detaches the old volume into unused1, because unused0 is taken
    # in the snapshot; a later section's line is never what the tool reads.
    [[ "$output" == *"qm set 100 --delete unused1"* ]]
    [[ "$output" != *"--delete unused0"* ]]
}

# LABQ-09: the replacement keeps the format of the disk it replaces.
@test "reset keeps a qcow2 efidisk qcow2" {
    command -v qemu-img >/dev/null || skip "qemu-img not installed"
    qemu-img convert -f raw -O qcow2 "$W/b.fd" "$VOLS/vm-102-disk-0.qcow2"
    printf '%s\n' "$VOLS/vm-102-disk-0.qcow2" > "$VOLS/nfs-store_vm-102-disk-0.qcow2.path"
    printf '%s\n' "bios: ovmf" "efidisk0: nfs-store:vm-102-disk-0.qcow2,efitype=4m,pre-enrolled-keys=1,size=528K" > "$CONF/102.conf"
    run_tool reset 102 --backup-dir "$BACKUPS"
    [ "$status" -eq 0 ]
    grep -qxF 'qm [set] [102] [--efidisk0] [nfs-store:1,efitype=4m,pre-enrolled-keys=1,format=qcow2]' "$CALLS"
    grep -q '^efidisk0: nfs-store:.*qcow2' "$CONF/102.conf"
    [[ "$output" == *"unused0"*"nfs-store:vm-102-disk-0.qcow2"* ]]
}

@test "reset keeps a raw efidisk raw, on the same storage and with the same options" {
    vm 100 "$W/b.fd"
    run_tool reset 100 --backup-dir "$BACKUPS" --dry-run
    [[ "$output" == *"local-lvm:1,efitype=4m,pre-enrolled-keys=0,format=raw"* ]]
}

@test "reset of a running VM exits 4, and --dry-run prints the command and runs nothing" {
    vm 100 "$W/b.fd"
    echo running > "$W/state-100"
    run_tool reset 100 --backup-dir "$BACKUPS"
    [ "$status" -eq 4 ]
    ! grep -q '^qm \[set\]' "$CALLS"
    echo stopped > "$W/state-100"
    run_tool reset 100 --backup-dir "$BACKUPS" --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"qm set 100 --efidisk0 local-lvm:1,efitype=4m,pre-enrolled-keys=0,format=raw"* ]]
    ! grep -q '^qm \[set\]' "$CALLS"
}

@test "no verb ever calls a power verb, on any path" {
    vm 100 "$W/b.fd"
    for args in "list 100" "export 100 $W/e.fd" "import 100 $W/a.fd --backup-dir $BACKUPS" "apply 100 --vars $W/a.fd --backup-dir $BACKUPS" "reset 100 --backup-dir $BACKUPS"; do
        # shellcheck disable=SC2086
        run_tool $args
    done
    echo running > "$W/state-100"
    run_tool reset 100 --backup-dir "$BACKUPS"
    run_tool import 100 "$W/a.fd" --backup-dir "$BACKUPS"
    [ ! -e "$W/power_called" ]
    ! grep -qE '^qm \[(start|stop|shutdown|reset|reboot|suspend|resume)\]' "$CALLS"
}

@test "a qcow2 efidisk is exported through qemu-img, and imported into the same file" {
    command -v qemu-img >/dev/null || skip "qemu-img not installed"
    qemu-img convert -f raw -O qcow2 "$W/b.fd" "$VOLS/vm-102-disk-0.qcow2"
    printf '%s\n' "$VOLS/vm-102-disk-0.qcow2" > "$VOLS/local-lvm_vm-102-disk-0.qcow2.path"
    printf '%s\n' "bios: ovmf" "efidisk0: local-lvm:vm-102-disk-0.qcow2,efitype=4m,size=528K" > "$CONF/102.conf"
    run_tool export 102 "$W/q.fd"
    [ "$status" -eq 0 ]
    cmp "$W/q.fd" "$W/b.fd"
    run_tool import 102 "$W/a.fd" --backup-dir "$BACKUPS"
    [ "$status" -eq 0 ]
    run_tool export 102 "$W/q2.fd" 
    cmp "$W/q2.fd" "$W/a.fd"
}

@test "the test directory is ignored when the script runs as root" {
    grep -q 'EUID' "$BUILDER"
    grep -n 'LAMBOOT_OVMF_VARS_TEST_BIN' "$BUILDER" | grep -q 'EUID'
}

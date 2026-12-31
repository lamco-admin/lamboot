#!/usr/bin/env bats
#
# A reinstall with a new partition table gives the ESP a new GUID, and the
# earlier install's LamBoot entry then names a partition that's gone. The
# installer deletes such entries before it looks for one to reuse, and leaves
# every entry whose partition is still on some disk.

load helper

OLD=dda5874a-76ba-449d-b7cc-475cf5727e2d
NEW=43bb2304-1b68-4e5d-8c94-5a03abce8b66
OTHER=0f0e0d0c-0b0a-0908-0706-050403020100

setup() {
    setup_mock_path
    # efibootmgr prints MOCK_EBM less the entries deleted so far, and logs
    # every deletion to EBM_LOG.
    export EBM_LOG="${BATS_TEST_TMPDIR}/ebm.log"
    : > "$EBM_LOG"
    cat > "${MOCK_BIN}/efibootmgr" <<'EOF'
#!/usr/bin/env bash
num=""
while [ $# -gt 0 ]; do
    case "$1" in
        --bootnum|-b) num="$2"; shift 2 ;;
        --delete-bootnum|-B) echo "delete $num" >> "$EBM_LOG"; shift ;;
        *) shift ;;
    esac
done
[ -n "$num" ] && exit "${MOCK_EBM_DELETE_RC:-0}"
deleted=$(sed -n 's/^delete //p' "$EBM_LOG")
printf '%s\n' "$MOCK_EBM" | while IFS= read -r line; do
    n=${line:4:4}
    printf '%s\n' "$deleted" | grep -qx -- "$n" && continue
    printf '%s\n' "$line"
done
EOF
    chmod +x "${MOCK_BIN}/efibootmgr"
    mock_stdout_var lsblk MOCK_LSBLK
    mock_stdout_var blkid MOCK_BLKID
    load_installer
}

entry() { printf 'Boot%s* LamBoot\tHD(1,GPT,%s,0x800,0x96000)/\\EFI\\LamBoot\\shimx64.efi' "$1" "$2"; }

@test "flex: the partition GUID is read from a modern efibootmgr line" {
    export MOCK_EBM="$(entry 0004 "${OLD^^}")"
    lb efi_entry_partuuid 0004
    [ "$output" = "$OLD" ]
}

@test "flex: the partition GUID is read from a File() device path" {
    export MOCK_EBM=$'Boot0004* LamBoot\tHD(1,GPT,'"$OLD"$',0x800,0x96000)/File(\\EFI\\LamBoot\\shimx64.efi)'
    lb efi_entry_partuuid 0004
    [ "$output" = "$OLD" ]
}

@test "flex: an entry printed without a device path gives no GUID" {
    export MOCK_EBM=$'Boot0004* LamBoot'
    lb efi_entry_partuuid 0004
    [ -z "$output" ]
}

@test "sec: an entry whose partition is gone is deleted" {
    export MOCK_EBM="$(entry 0004 "$OLD")"
    export MOCK_LSBLK="$NEW"$'\n'"9c82a786-1b98-4ae7-96e4-ace752d02f82"
    lbq remove_entries_for_missing_partitions
    [ "$(cat "$EBM_LOG")" = "delete 0004" ]
    lb find_lamboot_entry
    [ -z "$output" ]
}

@test "sec: the entry for this ESP is kept" {
    export MOCK_EBM="$(entry 0004 "$NEW")"
    export MOCK_LSBLK="${NEW^^}"
    lbq remove_entries_for_missing_partitions
    [ ! -s "$EBM_LOG" ]
}

@test "sec: an entry for another disk's partition that's still there is kept" {
    export MOCK_EBM="$(entry 0004 "$OTHER")"$'\n'"$(entry 0005 "$OLD")"
    export MOCK_LSBLK="$NEW"$'\n'"$OTHER"
    lbq remove_entries_for_missing_partitions
    [ "$(cat "$EBM_LOG")" = "delete 0005" ]
    lb find_lamboot_entry
    [ "$output" = "0004" ]
}

@test "sec: nothing is deleted when no partition GUIDs can be read" {
    export MOCK_EBM="$(entry 0004 "$OLD")"
    lbq remove_entries_for_missing_partitions
    [ ! -s "$EBM_LOG" ]
}

@test "flex: blkid supplies the GUIDs when lsblk has none" {
    export MOCK_EBM="$(entry 0004 "$OLD")"
    export MOCK_BLKID="$OLD"
    lbq remove_entries_for_missing_partitions
    [ ! -s "$EBM_LOG" ]
}

@test "sec: an entry printed without a device path is kept" {
    export MOCK_EBM=$'Boot0004* LamBoot'
    export MOCK_LSBLK="$NEW"
    lbq remove_entries_for_missing_partitions
    [ ! -s "$EBM_LOG" ]
}

@test "sec: a look-alike entry whose partition is gone isn't touched" {
    export MOCK_EBM=$'Boot0006* LamBoot Recovery\tHD(1,GPT,'"$OLD"$',0x800,0x96000)/\\EFI\\X\\x.efi'
    export MOCK_LSBLK="$NEW"
    lbq remove_entries_for_missing_partitions
    [ ! -s "$EBM_LOG" ]
}

@test "sec: a failed deletion is reported and the run goes on" {
    export MOCK_EBM="$(entry 0004 "$OLD")"
    export MOCK_LSBLK="$NEW"
    export MOCK_EBM_DELETE_RC=1
    lbq remove_entries_for_missing_partitions
    [ "$status" -eq 0 ]
}

# The first-boot service of an installation from outside (archinstall,
# Calamares) looks for an entry before the installer runs, so it has the check
# itself. The function is taken from the script the installer stages.
first_boot_forgets() {
    OPT_ROOT="${BATS_TEST_TMPDIR}/target"
    ESP="${OPT_ROOT}/boot"
    mkdir -p "$ESP"
    stage_first_boot_script > /dev/null 2>&1
    local body
    body=$(awk '/^forget_dead_entries\(\) \{/,/^}/' "${OPT_ROOT}/etc/lamboot/first-boot-nvram.sh")
    [ -n "$body" ]
    # The installer's own run() hides the one from bats.
    output=$(bash -c "_TAB=\$(printf '\t'); ${body}
forget_dead_entries")
}

@test "sec: the first-boot service deletes the entry of an installation that was wiped" {
    export MOCK_EBM="$(entry 0002 "$OLD")"$'\n'"$(entry 0004 "$OTHER")"
    export MOCK_LSBLK="$NEW"$'\n'"$OTHER"
    first_boot_forgets
    [ "$(cat "$EBM_LOG")" = "delete 0002" ]
    [[ "$output" == *"Boot0002 is an earlier installation's"* ]]
}

@test "sec: the first-boot service keeps this disk's entry, with a controller before HD() too" {
    export MOCK_EBM=$'Boot0002* LamBoot\tPciRoot(0x0)/Pci(0x1,0x0)/SCSI(0,0)/HD(1,GPT,'"${NEW^^}"$',0x800,0x200000)/\\EFI\\LamBoot\\lambootx64.efi'
    export MOCK_LSBLK="$NEW"
    first_boot_forgets
    [ ! -s "$EBM_LOG" ]
}

@test "sec: the first-boot service deletes nothing without partition GUIDs, and no look-alike" {
    export MOCK_EBM="$(entry 0002 "$OLD")"
    first_boot_forgets
    [ ! -s "$EBM_LOG" ]
    export MOCK_EBM=$'Boot0006* LamBoot Recovery\tHD(1,GPT,'"$OLD"$',0x800,0x96000)/\\EFI\\X\\x.efi'
    export MOCK_LSBLK="$NEW"
    first_boot_forgets
    [ ! -s "$EBM_LOG" ]
}

#!/usr/bin/env bats
#
# The ESP on a software RAID mirror: Each disk holds one half, which the firmware
# reads as a plain partition.
#
# flexibility: The mirror is accepted as the ESP, and each disk gets a boot entry,
#   the further ones right behind the first.
# security: An array the firmware can't read stays refused, a second run adds no
#   entry, a package upgrade leaves the boot order alone, and a foreign entry is
#   never taken for LamBoot's.
#
# The lsblk output is Fedora 45's with its ESP on /dev/md/esp.

load helper

setup() {
    setup_mock_path
    export MOCK_SOURCE=/dev/md125 MOCK_FSVER=1.0 MOCK_LEVEL=raid1
    export NVRAM="${BATS_TEST_TMPDIR}/nvram"
    mock_stdout_var findmnt MOCK_SOURCE
    cat > "${MOCK_BIN}/lsblk" <<'EOS'
#!/usr/bin/env bash
dev="${@: -1}"
case " $* " in
    *" -s "*)
        printf 'NAME="/dev/md125" TYPE="%s" FSVER="FAT32"\n' "$MOCK_LEVEL"
        for d in sda sdb; do
            printf 'NAME="/dev/%s3" TYPE="part" FSVER="%s"\nNAME="/dev/%s" TYPE="disk" FSVER=""\n' "$d" "$MOCK_FSVER" "$d"
        done ;;
    *" PARTTYPE "*) echo a19d880f-05fc-4d3b-a006-743f0f84911e ;;
    *" PARTN,PARTUUID "*) printf '1 aaaa-%s-1\n3 aaaa-%s-3\n' "${dev##*/}" "${dev##*/}" ;;
    *" PKNAME "*)
        d="${dev%3}"
        [[ "$1" == *p* ]] || d="${d##*/}"
        echo "$d"
        # Without -d the array on top is listed too.
        [[ "$1" == *d* ]] || echo "$dev" ;;
    *" PARTN "*) echo 3; [[ "$1" == *d* ]] || echo ;;
esac
EOS
    cat > "${MOCK_BIN}/efibootmgr" <<'EOS'
#!/usr/bin/env bash
order=$(awk '/^BootOrder:/ { print $2 }' "$NVRAM")
set_order() { { echo "BootOrder: $1"; grep -v '^BootOrder:' "$NVRAM"; } > "$NVRAM.new"; mv "$NVRAM.new" "$NVRAM"; }
case "$1" in
    --create)
        n=000$(( $(grep -c '^Boot0' "$NVRAM") + 1 ))
        while [ $# -gt 0 ]; do
            case "$1" in --disk) disk="$2" ;; --part) part="$2" ;; --label) label="$2" ;; esac
            shift
        done
        printf 'Boot%s* %s\tHD(%s,GPT,aaaa-%s-%s)/lambootx64.efi\n' "$n" "$label" "$part" "${disk##*/}" "$part" >> "$NVRAM"
        set_order "${n},${order}" ;;
    --bootorder) set_order "$2" ;;
    *) cat "$NVRAM" ;;
esac
EOS
    chmod +x "${MOCK_BIN}"/{lsblk,efibootmgr}
    printf 'BootOrder: 0002,0001\nBoot0001* Fedora\tHD(3,GPT,aaaa-sda-3)/shimx64.efi\nBoot0002* LamBoot\tHD(3,GPT,aaaa-sda-3)/lambootx64.efi\n' > "$NVRAM"
    load_installer
    ESP="${BATS_TEST_TMPDIR}/esp"
    run() { shift; "$@"; }
    efi_loader_path() { echo '\EFI\LamBoot\lambootx64.efi'; }
}

order() { awk '/^BootOrder:/ { print $2 }' "$NVRAM"; }

@test "flex: both halves of a mirror with its metadata at the end are listed" {
    [ "$(esp_mirror_members /dev/md125)" = $'/dev/sda3\n/dev/sdb3' ]
    MOCK_FSVER=0.90.0
    [ "$(esp_mirror_members /dev/md125)" = $'/dev/sda3\n/dev/sdb3' ]
}

@test "sec: an array the firmware can't read as a filesystem isn't an ESP" {
    MOCK_FSVER=1.2
    [ -z "$(esp_mirror_members /dev/md125)" ]
    MOCK_FSVER=1.0 MOCK_LEVEL=raid0
    [ -z "$(esp_mirror_members /dev/md125)" ]
}

@test "sec: a mirror elsewhere than at a place for the ESP isn't taken for one" {
    mkdir -p "${BATS_TEST_TMPDIR}/data/EFI"
    lb is_esp_partition "${BATS_TEST_TMPDIR}/data"
    [ "$status" -ne 0 ]
}

@test "flex: the first disk is the ESP's, and both are kept for their entries" {
    _resolve_esp_device
    [ "$ESP_DISK" = /dev/sda ]
    [ "$ESP_PARTNUM" = 3 ]
    [ "${ESP_MIRROR_PARTS[*]}" = "/dev/sda 3 /dev/sdb 3" ]
}

@test "flex: a plain ESP has no mirror parts" {
    MOCK_SOURCE=/dev/sda3 MOCK_LEVEL=part
    _resolve_esp_device
    [ "$ESP_DISK" = /dev/sda ]
    [ "${#ESP_MIRROR_PARTS[@]}" -eq 0 ]
    create_mirror_entries 0002
    [ "$(order)" = 0002,0001 ]
}

@test "flex: the other disk's entry comes right behind the first, once" {
    _resolve_esp_device
    create_mirror_entries 0002
    grep -qF $'Boot0003* LamBoot (mirror)\tHD(3,GPT,aaaa-sdb-3)' "$NVRAM"
    [ "$(order)" = 0002,0003,0001 ]
    create_mirror_entries 0002
    [ "$(grep -c 'LamBoot (mirror)' "$NVRAM")" -eq 1 ]
    [ "$(order)" = 0002,0003,0001 ]
}

@test "flex: a disk that was missing for a start gets its entry back" {
    printf 'BootOrder: 0002,0003,0001\nBoot0001* Fedora\tHD(3,GPT,aaaa-sdb-3)/shimx64.efi\nBoot0002* LamBoot\tPciRoot(0x0)/HD(3,GPT,aaaa-sdb-3)/lambootx64.efi\nBoot0003* LamBoot (mirror)\tHD(3,GPT,aaaa-sdb-3)/lambootx64.efi\n' > "$NVRAM"
    _resolve_esp_device
    create_mirror_entries 0002
    grep -qF $'Boot0004* LamBoot (mirror)\tHD(3,GPT,aaaa-sda-3)' "$NVRAM"
    [ "$(grep -c LamBoot "$NVRAM")" -eq 3 ]
}

@test "flex: with another system as the default the pair stays behind it" {
    _resolve_esp_device
    efibootmgr --bootorder 0001,0002
    create_mirror_entries 0002
    [ "$(order)" = 0001,0002,0003 ]
}

@test "sec: a package upgrade adds no entry" {
    _resolve_esp_device
    PACKAGE_UPGRADE=1
    create_mirror_entries 0002
    [ "$(order)" = 0002,0001 ]
}

@test "sec: only the exact label is LamBoot's mirror entry" {
    printf 'Boot0004* LamBoot (mirror) old\tHD(3)\nBoot0005* My LamBoot (mirror)\tHD(3)\nBoot0006  LamBoot (mirror)\tHD(3)\n' >> "$NVRAM"
    [ "$(find_lamboot_mirror_entries)" = 0006 ]
    [ "$(find_lamboot_entry)" = 0002 ]
}

#!/usr/bin/env bats
#
# Proxmox hosts with a ZFS or btrfs root: proxmox-boot-tool keeps the kernels,
# their entries and Proxmox's loader on ESPs that nothing mounts.
#
# flexibility: LamBoot finds such an ESP by itself, on the disk that has it, and
#   lists the entries that are there.
# security: it writes no entries, leaves Proxmox's loader the default, leaves
#   no mount behind, and refuses the layout whose kernels it can't use.

load helper

setup() {
    setup_mock_path
    BY="${BATS_TEST_TMPDIR}/by-uuid" DISKS="${BATS_TEST_TMPDIR}/disks" MOUNTS="${BATS_TEST_TMPDIR}/mounts"
    mkdir -p "$BY" "$DISKS"
    : > "$MOUNTS"
    export LAMBOOT_PBT_UUIDS="${BATS_TEST_TMPDIR}/uuids" LAMBOOT_BY_UUID="$BY" BY DISKS MOUNTS
    printf 'AAAA-0001\nBBBB-0002\n' > "$LAMBOOT_PBT_UUIDS"
    local u
    for u in AAAA-0001 BBBB-0002; do
        mkdir -p "${DISKS}/${u}/loader/entries" "${DISKS}/${u}/EFI"
        : > "${DISKS}/${u}/loader/entries/proxmox-6.17.2-1-pve.conf"
        : > "${BY}/${u}"
    done
    # A mount is a link to the disk's tree, and a line in $MOUNTS.
    cat > "${MOCK_BIN}/mount" <<'MOCK'
#!/usr/bin/env bash
dev="${@: -2:1}" at="${@: -1}"
rmdir "$at" && ln -s "${DISKS}/${dev##*/}" "$at" && echo "$dev $at" >> "$MOUNTS"
MOCK
    cat > "${MOCK_BIN}/umount" <<'MOCK'
#!/usr/bin/env bash
rm "$1" && mkdir "$1" && grep -v " $1\$" "$MOUNTS" > "${MOUNTS}.new"
mv "${MOUNTS}.new" "$MOUNTS"
MOCK
    cat > "${MOCK_BIN}/findmnt" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
    *TARGET*--source*) awk -v d="${!#}" '$1 == d { print $2 }' "$MOUNTS" ;;
    *UUID*--target*) awk -v t="${!#}" '$2 == t { sub(/.*\//, "", $1); print $1 }' "$MOUNTS" ;;
esac
MOCK
    chmod +x "${MOCK_BIN}/mount" "${MOCK_BIN}/umount" "${MOCK_BIN}/findmnt"
    load_installer
    validate_esp() { [ -d "$1/EFI" ]; }
    OPT_ROOT="" ESP="" IS_CHROOT=0
}

# The first ESP as proxmox-boot-tool makes it with GRUB, LamBoot on it.
grub_esp() {
    GESP="${DISKS}/AAAA-0001"
    rm "${GESP}"/loader/entries/*.conf
    mkdir -p "${GESP}/EFI/proxmox" "${GESP}/EFI/LamBoot"
    : > "${GESP}/EFI/proxmox/grubx64.efi"
    local v
    for v in 6.17.2-1-pve 6.17.13-21-pve; do : > "${GESP}/vmlinuz-${v}"; : > "${GESP}/initrd.img-${v}"; done
}

# The hook as proxmox-boot-tool's update-grub runs it.
pbt_entries() {
    export LAMBOOT_PCRLOCK_TOOL=/bin/true
    cat > "${MOCK_BIN}/findmnt" <<'MOCK'
#!/usr/bin/env bash
case "$*" in *FSTYPE*) echo zfs ;; *SOURCE*) echo rpool/ROOT/pve-1 ;; esac
MOCK
    env GRUB_CMDLINE_LINUX="root=ZFS=rpool/ROOT/pve-1 boot=zfs" GRUB_CMDLINE_LINUX_DEFAULT="quiet" \
        bash "${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook" pbt-entries "$1"
}

@test "flex: with GRUB, each kernel on the ESP has an entry with GRUB's options, and one that goes takes its entry along" {
    grub_esp
    pbt_entries "$GESP"
    [ "$(ls "${GESP}/loader/entries" | xargs)" = "proxmox-6.17.13-21-pve.conf proxmox-6.17.2-1-pve.conf" ]
    grep -qx 'options    root=ZFS=rpool/ROOT/pve-1 ro boot=zfs quiet' "${GESP}/loader/entries/proxmox-6.17.2-1-pve.conf"
    grep -qx 'linux      /vmlinuz-6.17.2-1-pve' "${GESP}/loader/entries/proxmox-6.17.2-1-pve.conf"
    rm "${GESP}/vmlinuz-6.17.2-1-pve"
    rm "${GESP}/initrd.img-6.17.13-21-pve"
    pbt_entries "$GESP"
    [ "$(ls "${GESP}/loader/entries" | xargs)" = "proxmox-6.17.13-21-pve.conf" ]
}

@test "sec: the hook leaves an ESP without LamBoot, one with systemd-boot, and entries by others alone" {
    grub_esp
    echo 'title mine' > "${GESP}/loader/entries/proxmox-mine.conf"
    pbt_entries "$GESP"
    [ "$(cat "${GESP}/loader/entries/proxmox-mine.conf")" = "title mine" ]
    rm "${GESP}/EFI/proxmox/grubx64.efi" "${GESP}"/loader/entries/*pve.conf
    pbt_entries "$GESP"
    [ "$(ls "${GESP}/loader/entries")" = proxmox-mine.conf ]
    pbt_entries "${DISKS}/BBBB-0002"
    [ "$(ls "${DISKS}/BBBB-0002/loader/entries")" = proxmox-6.17.2-1-pve.conf ]
    [ ! -s "${DISKS}/BBBB-0002/loader/entries/proxmox-6.17.2-1-pve.conf" ]
}

@test "flex: the first of proxmox-boot-tool's ESPs is mounted for the run and unmounted after it" {
    mount_pbt_esp
    [ -e "${ESP}/loader/entries/proxmox-6.17.2-1-pve.conf" ]
    [ "$(cut -d' ' -f1 "$MOUNTS")" = "${BY}/AAAA-0001" ]
    _lamboot_cleanup
    [ ! -s "$MOUNTS" ]
    [ ! -e "$ESP" ]
}

@test "flex: the ESP that has LamBoot comes before the first one, and one that's gone is passed over" {
    mkdir -p "${DISKS}/BBBB-0002/EFI/LamBoot"
    : > "${DISKS}/BBBB-0002/${MANIFEST_PATH}"
    mount_pbt_esp
    [ "$(cut -d' ' -f1 "$MOUNTS")" = "${BY}/BBBB-0002" ]
    _lamboot_cleanup
    rm "${BY}/AAAA-0001" "${DISKS}/BBBB-0002/${MANIFEST_PATH}"
    mount_pbt_esp
    [ "$(cut -d' ' -f1 "$MOUNTS")" = "${BY}/BBBB-0002" ]
    _lamboot_cleanup
}

@test "sec: an ESP somebody mounted is used where it is and stays mounted" {
    ln -s "${DISKS}/AAAA-0001" "${BATS_TEST_TMPDIR}/mine"
    echo "${BY}/AAAA-0001 ${BATS_TEST_TMPDIR}/mine" > "$MOUNTS"
    mount_pbt_esp
    [ "$ESP" = "${BATS_TEST_TMPDIR}/mine" ]
    _lamboot_cleanup
    [ -s "$MOUNTS" ]
}

@test "sec: no entries, no other default and no GRUB mode there, unless the default was asked for" {
    mount_pbt_esp
    OPT_PROXMOX_HOST=1 OPT_PROXMOX_HOST_REPLACE_GRUB=1
    detect_pbt_host
    [ "$PBT_HOST$OPT_NO_BLS$OPT_SET_DEFAULT$OPT_PROXMOX_HOST$OPT_PROXMOX_HOST_REPLACE_GRUB" = 11000 ]
    OPT_SET_DEFAULT=1 OPT_SET_DEFAULT_EXPLICIT=1
    detect_pbt_host
    [ "$OPT_SET_DEFAULT" = 1 ]
    _lamboot_cleanup
}

@test "sec: an ESP of the tool's without kernels is refused, but LamBoot can be removed there" {
    rm "${DISKS}"/*/loader/entries/*.conf
    mount_pbt_esp
    # The installer has a run of its own, so not bats' here.
    out=$( (detect_pbt_host) 2>&1 ) && rc=0 || rc=$?
    [ "$rc" -eq 7 ]
    [[ "$out" == *"keeps no kernels"* ]]
    OPT_REMOVE=1
    detect_pbt_host
    _lamboot_cleanup
}

@test "flex: with GRUB on the ESP, as under Secure Boot, LamBoot writes the entries itself" {
    grub_esp
    mount_pbt_esp
    detect_pbt_host
    [ "$PBT_HOST$PBT_GRUB" = 11 ]
    grep -q 'pbt-entries /boot' <<< "$(pbt_grub_script)"
    sh -n <<< "$(pbt_grub_script)"
    _lamboot_cleanup
}

@test "sec: another ESP, a target root and a host without the list aren't touched" {
    mkdir -p "${BATS_TEST_TMPDIR}/usb/EFI"
    ESP="${BATS_TEST_TMPDIR}/usb"
    detect_pbt_host
    [ "$PBT_HOST" = 0 ]
    OPT_ROOT="${BATS_TEST_TMPDIR}/target"
    ! mount_pbt_esp
    OPT_ROOT=""
    : > "$LAMBOOT_PBT_UUIDS"
    ! mount_pbt_esp
    [ ! -s "$MOUNTS" ]
}

@test "flex: the path of such an ESP isn't recorded, and an old record of one isn't used" {
    grep -q '(( PBT_HOST )) || echo "esp=' "${BATS_TEST_DIRNAME}/../../lamboot-install"
    recorded_option() { echo "${BATS_TEST_TMPDIR}/gone"; }
    [ -z "$(recorded_esp)" ]
    : > "$LAMBOOT_PBT_UUIDS"
    [ "$(recorded_esp)" = "${BATS_TEST_TMPDIR}/gone" ]
}

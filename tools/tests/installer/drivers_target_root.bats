#!/usr/bin/env bats
#
# Phase 2 under --root decides on the TARGET's /boot. Up to 0.16.5 it asked
# the live system's mount table about /boot and /, so a Calamares or
# archinstall run judged the installer image instead of the system being
# installed.
#
# flexibility: a target with /boot on the ESP, on its own partition or on the
#   root filesystem, mounted for the install or only described by its fstab,
#   gets the same decision it would get installing on itself.
# security: the live system's filesystems never decide anything for the
#   target, and an unknown /boot filesystem never sends the installer looking
#   for a driver named after nothing.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    ARCH="x86_64"
    TARGET="${BATS_TEST_TMPDIR}/target"
    SRC_DIR="${BATS_TEST_TMPDIR}/src"
    OUT="${BATS_TEST_TMPDIR}/out"
    mkdir -p "${TARGET}/etc" "${SRC_DIR}/EFI/LamBoot"
    OPT_ROOT="$TARGET"
    ESP="${TARGET}/boot/efi"
    mkdir -p "${ESP}/${EFI_DIR}/drivers"
    OPT_SIGNED=0
    OPT_WITH_DRIVERS=-1
    OPT_WITH_DRIVERS_LEGACY="auto"
    OPT_VERBOSE=0
    LAMBOOT_NATIVE_FS_LOADED=1
    LAMBOOT_NATIVE_FS_COMPILED=""
    NEED_FS_DRIVER=0
    BOOT_FSTYPE=""

    # The live system's mounts are in the table in every test, so a phase 2
    # that consults them shows up as a wrong BOOT_FSTYPE.
    MOCK_MOUNTS="/ overlay airootfs
/boot iso9660 /dev/sr0"
    export MOCK_MOUNTS
    mock_mount_table
}

# phase2 — run phase 2 in this shell, its messages to $OUT.
phase2() {
    phase2_assess_drivers > "$OUT" 2>&1 || true
}

@test "sec: a target with f2fs /boot is told it needs a driver, whatever the live system runs on" {
    mounts "${TARGET} ext4 /dev/vda2" "${TARGET}/boot f2fs /dev/vda3" "${ESP} vfat /dev/vda1"
    phase2
    [ "$BOOT_FSTYPE" = "f2fs" ]
    [ "$NEED_FS_DRIVER" -eq 1 ]
    grep -qF "${ESP}/${EFI_DIR}/drivers/f2fs_x64.efi" "$OUT"
}

@test "sec: the live system's own /boot and root draw no driver warning for a target LamBoot reads" {
    mounts "${TARGET} btrfs /dev/vda2" "${ESP} vfat /dev/vda1"
    phase2
    [ "$BOOT_FSTYPE" = "btrfs" ]
    [ "$NEED_FS_DRIVER" -eq 0 ]
    [ "$(grep -c WARNING "$OUT")" -eq 0 ]
}

@test "flex: a target whose /boot is the ESP needs no driver" {
    ESP="${TARGET}/boot"
    mkdir -p "${ESP}/${EFI_DIR}/drivers"
    mounts "${TARGET} xfs /dev/vda2" "${TARGET}/boot vfat /dev/vda1"
    phase2
    [ "$BOOT_FSTYPE" = "vfat" ]
    [ "$NEED_FS_DRIVER" -eq 0 ]
    [ "$(grep -c WARNING "$OUT")" -eq 0 ]
}

@test "flex: a separate /boot LamBoot reads natively needs no driver" {
    mounts "${TARGET} f2fs /dev/vda3" "${TARGET}/boot ext4 /dev/vda2" "${ESP} vfat /dev/vda1"
    phase2
    [ "$BOOT_FSTYPE" = "ext4" ]
    [ "$NEED_FS_DRIVER" -eq 0 ]
}

@test "flex: an unmounted image tree is judged by its fstab, /boot first" {
    printf '%s\n' "# /etc/fstab" "UUID=1 / ext4 defaults 0 1" "UUID=2 /boot f2fs defaults 0 2" > "${TARGET}/etc/fstab"
    phase2
    [ "$BOOT_FSTYPE" = "f2fs" ]
    [ "$NEED_FS_DRIVER" -eq 1 ]
}

@test "flex: an unmounted image tree with /boot on its root filesystem is judged by the root entry" {
    printf '%s\n' "UUID=1 / btrfs subvol=@ 0 0" "UUID=3 /boot/efi vfat umask=0077 0 2" > "${TARGET}/etc/fstab"
    phase2
    [ "$BOOT_FSTYPE" = "btrfs" ]
    [ "$NEED_FS_DRIVER" -eq 0 ]
    [ "$(grep -c WARNING "$OUT")" -eq 0 ]
}

@test "sec: an unmounted image tree with no fstab gets no driver decision, and says why" {
    OPT_WITH_DRIVERS=1
    OPT_VERBOSE=1
    phase2
    [ "$(grep -c vfat "$OUT")" -eq 0 ]
    [ -z "$BOOT_FSTYPE" ]
    [ "$NEED_FS_DRIVER" -eq 0 ]
    grep -qF "Can't tell which filesystem the target's /boot is on" "$OUT"
    [ "$(grep -c 'No filesystem driver available' "$OUT")" -eq 0 ]
}

@test "flex: installing on the running system still reads its own /boot" {
    OPT_ROOT=""
    ESP="/boot/efi"
    MOCK_MOUNTS="/ ext4 /dev/sda2
/boot f2fs /dev/sda3
/boot/efi vfat /dev/sda1"
    export MOCK_MOUNTS
    phase2
    [ "$BOOT_FSTYPE" = "f2fs" ]
    [ "$NEED_FS_DRIVER" -eq 1 ]
}

#!/usr/bin/env bats
#
# Dual contract for the installer's driver handling once the release packages
# stopped shipping third-party filesystem drivers (0.17.0, SDS-6 v1.2).
#
# flexibility: an upgrade from a release that installed a driver keeps one the
#   system still needs and keeps it in the manifest, so --remove still finds it;
#   a reduced build keeps the xfs/zfs drivers it can't replace; a user's own
#   driver is used where it sits.
# security: the installer never claims a file it didn't install, never deletes
#   a driver for a filesystem the paired binary can't read, and a manifest line
#   outside the drivers directory is never carried into it.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    ARCH="x86_64"
    ESP="${BATS_TEST_TMPDIR}/esp"
    SRC_DIR="${BATS_TEST_TMPDIR}/src"
    DRV="${ESP}/${EFI_DIR}/drivers"
    mkdir -p "${DRV}/aarch64" "${SRC_DIR}/EFI/LamBoot"
    MANIFEST_ENTRIES=()
    OPT_DRY_RUN=0
    OPT_UPDATE=1
    OPT_SIGNED=0
    OPT_WITH_DRIVERS=-1
    OPT_WITH_DRIVERS_LEGACY="auto"
    # Full build: every native reader compiled in. Tests for a reduced build
    # set LAMBOOT_NATIVE_FS_COMPILED themselves.
    LAMBOOT_NATIVE_FS_LOADED=1
    LAMBOOT_NATIVE_FS_COMPILED=""
}

# old_manifest REL... — an install manifest as an earlier release left it.
old_manifest() {
    local rel
    {
        echo "# LamBoot Install Manifest"
        echo "# Version: 0.16.5"
        for rel in "$@"; do
            echo "sha256:0000  ${rel}"
        done
    } > "${ESP}/${MANIFEST_PATH}"
}

tracked() {
    local entry
    for entry in "${MANIFEST_ENTRIES[@]}"; do
        [ "${entry#*  }" = "$1" ] && return 0
    done
    return 1
}

# ===========================================================================
# prune_natively_covered_drivers
# ===========================================================================

@test "flex: --update prunes every driver LamBoot reads natively, xfs and zfs included" {
    local f
    for f in ext4_x64.efi ext2_x64-signed.efi btrfs_x64.efi xfs_x64.efi zfs_x64.efi aarch64/ext4_aa64.efi; do
        printf 'drv' > "${DRV}/${f}"
    done
    lbq prune_natively_covered_drivers
    [ "$status" -eq 0 ]
    for f in ext4_x64.efi ext2_x64-signed.efi btrfs_x64.efi xfs_x64.efi zfs_x64.efi aarch64/ext4_aa64.efi; do
        [ ! -e "${DRV}/${f}" ]
    done
}

@test "sec: a driver for a filesystem LamBoot can't read is never pruned" {
    printf 'drv' > "${DRV}/f2fs_x64.efi"
    printf 'drv' > "${DRV}/ntfs_x64.efi"
    printf 'drv' > "${DRV}/iso9660_x64.efi"
    lbq prune_natively_covered_drivers
    [ -f "${DRV}/f2fs_x64.efi" ]
    [ -f "${DRV}/ntfs_x64.efi" ]
    [ -f "${DRV}/iso9660_x64.efi" ]
}

@test "sec: a reduced build without the xfs and zfs readers keeps their drivers" {
    LAMBOOT_NATIVE_FS_COMPILED="fat,ext2,ext3,ext4,btrfs"
    printf 'drv' > "${DRV}/xfs_x64.efi"
    printf 'drv' > "${DRV}/zfs_x64.efi"
    printf 'drv' > "${DRV}/ext4_x64.efi"
    lbq prune_natively_covered_drivers
    [ -f "${DRV}/xfs_x64.efi" ]
    [ -f "${DRV}/zfs_x64.efi" ]
    [ ! -e "${DRV}/ext4_x64.efi" ]
}

@test "flex: the licence files go once no driver is left" {
    printf 'drv' > "${DRV}/xfs_x64.efi"
    printf 'gpl' > "${DRV}/LICENSE-GPL-2.0.txt"
    printf 'notice' > "${DRV}/NOTICE"
    lbq prune_natively_covered_drivers
    [ ! -e "${DRV}/LICENSE-GPL-2.0.txt" ]
    [ ! -e "${DRV}/NOTICE" ]
}

@test "flex: the licence file stays while a driver it covers remains" {
    printf 'drv' > "${DRV}/f2fs_x64.efi"
    printf 'drv' > "${DRV}/ext4_x64.efi"
    printf 'gpl' > "${DRV}/LICENSE-GPL-2.0.txt"
    lbq prune_natively_covered_drivers
    [ -f "${DRV}/LICENSE-GPL-2.0.txt" ]
    [ ! -e "${DRV}/ext4_x64.efi" ]
}

@test "flex: pruning only runs on --update in auto mode" {
    printf 'drv' > "${DRV}/ext4_x64.efi"
    OPT_UPDATE=0
    lbq prune_natively_covered_drivers
    [ -f "${DRV}/ext4_x64.efi" ]
    OPT_UPDATE=1
    OPT_WITH_DRIVERS_LEGACY="all"
    lbq prune_natively_covered_drivers
    [ -f "${DRV}/ext4_x64.efi" ]
}

@test "flex: --dry-run prunes nothing" {
    printf 'drv' > "${DRV}/ext4_x64.efi"
    OPT_DRY_RUN=1
    lbq prune_natively_covered_drivers
    [ -f "${DRV}/ext4_x64.efi" ]
}

# ===========================================================================
# retrack_installed_driver_files
# ===========================================================================

@test "flex: a driver an earlier release installed stays in the manifest" {
    printf 'drv' > "${DRV}/f2fs_x64.efi"
    printf 'gpl' > "${DRV}/LICENSE-GPL-2.0.txt"
    old_manifest "${EFI_DIR}/lambootx64.efi" "${EFI_DIR}/drivers/f2fs_x64.efi" \
                 "${EFI_DIR}/drivers/LICENSE-GPL-2.0.txt"
    lbq retrack_installed_driver_files
    [ "$status" -eq 0 ]
    tracked "${EFI_DIR}/drivers/f2fs_x64.efi"
    tracked "${EFI_DIR}/drivers/LICENSE-GPL-2.0.txt"
    # Only drivers-directory rows are carried; the rest is this run's job.
    ! tracked "${EFI_DIR}/lambootx64.efi"
}

@test "sec: a driver the user added is used but never claimed" {
    printf 'drv' > "${DRV}/ntfs_x64.efi"
    old_manifest "${EFI_DIR}/lambootx64.efi"
    lbq retrack_installed_driver_files
    ! tracked "${EFI_DIR}/drivers/ntfs_x64.efi"
}

@test "flex: a pruned or deleted driver drops out of the manifest" {
    old_manifest "${EFI_DIR}/drivers/ext4_x64.efi"
    lbq retrack_installed_driver_files
    [ "${#MANIFEST_ENTRIES[@]}" -eq 0 ]
}

@test "flex: a driver this run installed isn't recorded twice" {
    printf 'drv' > "${DRV}/f2fs_x64.efi"
    manifest_add "${EFI_DIR}/drivers/f2fs_x64.efi"
    old_manifest "${EFI_DIR}/drivers/f2fs_x64.efi"
    lbq retrack_installed_driver_files
    [ "${#MANIFEST_ENTRIES[@]}" -eq 1 ]
}

@test "sec: manifest rows outside the drivers directory or malformed are never carried" {
    printf 'x' > "${ESP}/${EFI_DIR}/policy.toml"
    {
        echo "sha256:0000  ${EFI_DIR}/policy.toml"
        echo "${EFI_DIR}/drivers/f2fs_x64.efi"
        echo "sha256:0000  ${EFI_DIR}/drivers/../policy.toml"
    } > "${ESP}/${MANIFEST_PATH}"
    printf 'drv' > "${DRV}/f2fs_x64.efi"
    lbq retrack_installed_driver_files
    [ "${#MANIFEST_ENTRIES[@]}" -eq 0 ]
}

# ===========================================================================
# install_drivers + phase 2 when the package ships no drivers
# ===========================================================================

@test "flex: with no driver in the package, install_drivers installs nothing and doesn't fail" {
    NEED_FS_DRIVER=1
    BOOT_FSTYPE="f2fs"
    lbq install_drivers
    [ "$status" -eq 0 ]
    [ "${#MANIFEST_ENTRIES[@]}" -eq 0 ]
    [ ! -e "${DRV}/f2fs_x64.efi" ]
}

@test "flex: a driver present in the source tree is still installed and tracked" {
    mkdir -p "${SRC_DIR}/EFI/LamBoot/drivers"
    printf 'drv' > "${SRC_DIR}/EFI/LamBoot/drivers/f2fs_x64.efi"
    NEED_FS_DRIVER=1
    BOOT_FSTYPE="f2fs"
    lbq install_drivers
    [ -f "${DRV}/f2fs_x64.efi" ]
    tracked "${EFI_DIR}/drivers/f2fs_x64.efi"
}

phase2_output() {
    mock_rc mountpoint MOCK_MOUNTPOINT_RC
    MOCK_MOUNTPOINT_RC=1
    export MOCK_MOUNTPOINT_RC
    mock_stdout_var findmnt MOCK_FINDMNT
    MOCK_FINDMNT="$1"
    export MOCK_FINDMNT
    NEED_FS_DRIVER=0
    phase2_assess_drivers 2>&1
}

@test "flex: phase 2 says how to supply a driver LamBoot no longer ships" {
    local out
    out=$(phase2_output f2fs)
    [[ "$out" == *"ships no filesystem drivers"* ]]
    [[ "$out" == *"${EFI_DIR}/drivers/f2fs_x64.efi"* ]]
}

@test "flex: phase 2 keeps a driver already on the ESP without warning" {
    printf 'drv' > "${DRV}/f2fs_x64.efi"
    local out
    out=$(phase2_output f2fs)
    [[ "$out" == *"already on the ESP"* ]]
    [[ "$out" != *"WARNING"* ]]
}

@test "flex: phase 2 needs no driver for a filesystem LamBoot reads itself" {
    local out
    out=$(phase2_output xfs)
    [[ "$out" != *"WARNING"* ]]
}

# ===========================================================================
# --capabilities via_driver
# ===========================================================================

@test "flex: via_driver is empty when no driver ships in the tree" {
    lb via_driver_fs_json
    [ "$output" = "[]" ]
}

@test "flex: via_driver names a filesystem whose driver is present" {
    mkdir -p "${SRC_DIR}/EFI/LamBoot/drivers"
    printf 'drv' > "${SRC_DIR}/EFI/LamBoot/drivers/f2fs_x64.efi"
    printf 'drv' > "${SRC_DIR}/EFI/LamBoot/drivers/xfs_x64.efi"
    lb via_driver_fs_json
    [ "$output" = '["f2fs"]' ]
}

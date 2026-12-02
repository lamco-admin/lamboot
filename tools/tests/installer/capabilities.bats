#!/usr/bin/env bats
#
# --capabilities reports what the paired binary can read.
#
# flexibility: a full build reports every native filesystem.
# security: a reduced build is never reported as reading filesystems it
#   leaves out, whichever layout the installer runs from. --capabilities runs
#   before the architecture is detected, and used to look for a binary with
#   no name, so it never read the reduced build's record.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    DIST="${BATS_TEST_TMPDIR}/dist"
    mkdir -p "${DIST}/EFI/LamBoot"
    export LAMBOOT_DIST="$DIST"
    ARCH=""
    SRC_DIR=""
    LAMBOOT_NATIVE_FS_LOADED=0
    LAMBOOT_NATIVE_FS_COMPILED=""
    export MOCK_UNAME=x86_64
    mock_stdout_var uname MOCK_UNAME
}

@test "sec: a reduced build reports only the filesystems it reads" {
    printf 'PE....LAMBOOT_NATIVE_FS=ext4,btrfs,lvm,fat\0....' > "${DIST}/EFI/LamBoot/lambootx64.efi"
    out=$(emit_capabilities)
    native=$(printf '%s' "$out" | jq -c '.filesystems.native')
    [[ "$native" == *ext4* ]]
    [[ "$native" != *xfs* ]]
    [[ "$native" != *zfs* ]]
}

@test "flex: a binary without the record counts as a full build" {
    printf 'PE....no record here....' > "${DIST}/EFI/LamBoot/lambootx64.efi"
    out=$(emit_capabilities)
    native=$(printf '%s' "$out" | jq -c '.filesystems.native')
    [[ "$native" == *xfs* ]]
    [[ "$native" == *ext4* ]]
}

#!/usr/bin/env bats
#
# The names UEFI gives binaries follow the architecture: shimx64.efi,
# grubx64.efi and BOOTX64.EFI on x86_64, shimaa64.efi, grubaa64.efi and
# BOOTAA64.EFI on aarch64.
#
# flexibility: one installer serves both architectures; the shim chain, the
#   places a distribution's shim is looked for and the fallback path all use
#   the running machine's names.
# security: on aarch64 the boot entry under Secure Boot names LamBoot's copy
#   of shimaa64.efi, never an x86_64 name the firmware couldn't start.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    ESP="${BATS_TEST_TMPDIR}/esp"
    OPT_ROOT=""
    OPT_NO_SHIM=0
}

as_arch() {
    export MOCK_UNAME="$1"
    mock_stdout_var uname MOCK_UNAME
    detect_arch
}

@test "flex: detect_arch sets the x86_64 names" {
    as_arch x86_64
    [ "$ARCH" = x86_64 ]
    [ "$EFI_SUFFIX" = x64 ]
    [ "$(fallback_name)" = BOOTX64.EFI ]
}

@test "flex: detect_arch sets the aarch64 names" {
    as_arch aarch64
    [ "$ARCH" = aarch64 ]
    [ "$EFI_SUFFIX" = aa64 ]
    [ "$(fallback_name)" = BOOTAA64.EFI ]
    [ "$(efi_binary)" = lambootaa64.efi ]
}

@test "sec: under Secure Boot on aarch64 the entry names shimaa64.efi" {
    as_arch aarch64
    SECURE_BOOT=1
    SHIM_SOURCE=/some/shim
    [ "$(efi_loader_path)" = '\EFI\LamBoot\shimaa64.efi' ]
}

@test "flex: without shim on aarch64 the entry names lambootaa64.efi" {
    as_arch aarch64
    SECURE_BOOT=0
    SHIM_SOURCE=""
    [ "$(efi_loader_path)" = '\EFI\LamBoot\lambootaa64.efi' ]
}

@test "flex: a distribution's shim is looked for under the aarch64 names" {
    as_arch aarch64
    local output
    output=$(distro_shim_esp_paths)
    [[ "$output" == *"/EFI/debian/shimaa64.efi"* ]]
    [[ "$output" == *"/EFI/BOOT/BOOTAA64.EFI"* ]]
    [[ "$output" != *"x64"* ]]
    [[ "$output" != *"X64"* ]]
    output=$(distro_shim_package_paths)
    [[ "$output" == *"/usr/lib/shim/shimaa64.efi.signed"* ]]
    [[ "$output" != *"x64"* ]]
}

@test "flex: the x86_64 search list is unchanged" {
    as_arch x86_64
    local output
    output=$(distro_shim_esp_paths)
    [[ "$output" == *"/EFI/debian/shimx64.efi"* ]]
    [[ "$output" == *"/EFI/BOOT/BOOTX64.EFI"* ]]
    [[ "$output" != *"aa64"* ]]
}

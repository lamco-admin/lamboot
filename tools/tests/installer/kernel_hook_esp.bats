#!/usr/bin/env bats
#
# Where the kernel hook finds the ESP, and what an entry's paths are there.
#
# flexibility: an ESP at /boot, /boot/efi or /efi is found, behind an automount
#   too, and a separate XBOOTLDR /boot takes the entries.
# security: a plain /boot or XBOOTLDR partition is never taken for the ESP.

load helper

HOOK="${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"
ESP_TYPE=c12a7328-f81f-11d2-ba4b-00a0c93ec93b
XBOOTLDR_TYPE=bc13c2ff-59e6-4262-a352-b275fd6f7172

setup() {
    setup_mock_path
    # shellcheck disable=SC1090
    source "$HOOK"
    set +u +o pipefail
    SYSROOT="${BATS_TEST_TMPDIR}/root"
    MOCK_MOUNTS="/ ext4 /dev/vda3"
    mock_mount_table
    in_foreign_root() { return 1; }
    printf '%s\n' '#!/usr/bin/env bash' 'dev="${!#}"' \
        'while read -r d t; do [ "$d" = "$dev" ] && echo "$t"; done <<< "$MOCK_PARTTYPES"' \
        'exit 0' > "${MOCK_BIN}/lsblk"
    chmod +x "${MOCK_BIN}/lsblk"
    export MOCK_PARTTYPES="/dev/vda1 ${ESP_TYPE}
/dev/vda2 ${XBOOTLDR_TYPE}"
}

layout() {
    find_esp
    resolve_bls_dir
    PREFIX=$(boot_path_prefix)
    echo "$ESP $BLS_DIR $(bls_path /boot/vmlinuz-7.0)"
}

@test "ESP at /boot: entries go there, with paths from its root" {
    mounts "/boot vfat /dev/vda1"
    lb layout
    [ "$output" = "/boot /boot/loader/entries /vmlinuz-7.0" ]
}

@test "ESP at /boot/efi with /boot on the root filesystem keeps the /boot/ prefix" {
    mounts "/boot/efi vfat /dev/vda1"
    lb layout
    [ "$output" = "/boot/efi /boot/efi/loader/entries /boot/vmlinuz-7.0" ]
}

@test "ESP at /efi with a vfat XBOOTLDR /boot: entries go to /boot" {
    mounts "/efi vfat /dev/vda1" "/boot vfat /dev/vda2"
    lb layout
    [ "$output" = "/efi /boot/loader/entries /vmlinuz-7.0" ]
}

@test "a plain /boot or an XBOOTLDR /boot alone is not the ESP" {
    mounts "/boot ext4 /dev/vda2"
    lb find_esp
    [ "$status" -ne 0 ]
    MOCK_MOUNTS="/boot vfat /dev/vda2"
    lb find_esp
    [ "$status" -ne 0 ]
}

@test "an untyped vfat /boot with LamBoot on it is the ESP" {
    MOCK_PARTTYPES=""
    mounts "/boot vfat /dev/vda1"
    mkdir -p "${SYSROOT}/boot/EFI/LamBoot"
    lb layout
    [ "$output" = "/boot /boot/loader/entries /vmlinuz-7.0" ]
}

@test "an automounted ESP at /boot is read before it's judged" {
    mounts "/boot vfat /dev/vda1"
    trigger_automount() { echo "$1" >> "${BATS_TEST_TMPDIR}/triggered"; }
    find_esp
    grep -qx /boot "${BATS_TEST_TMPDIR}/triggered"
    [ "$ESP" = /boot ]
}

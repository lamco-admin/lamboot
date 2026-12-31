#!/usr/bin/env bats
#
# Whole runs of the installer over a UKI-only Arch root, and over entries an
# --update must keep.
#
# flexibility: a UKI-only Arch installs cleanly, and --update takes away the
#   entries without an initrd that an older install left.
# security: --update doesn't rewrite an entry whose kernel is there.

bats_require_minimum_version 1.5.0

load cli_helper

VER=6.12.4-arch1-1

setup() {
    cli_setup
    mkdir -p "${ROOT}/usr/lib/kernel/install.d"
    CONF_DIR="${ESP_PATH}/loader/entries"
}

arch_uki_only() {
    printf 'ID=arch\nPRETTY_NAME="Arch Linux"\n' > "${ROOT}/etc/os-release"
    rm "${ROOT}"/boot/vmlinuz-* "${ROOT}"/boot/initrd.img-*
    printf 'kernel\n' > "${ROOT}/boot/vmlinuz-linux"
    mkdir -p "${ROOT}/etc/mkinitcpio.d" "${ESP_PATH}/EFI/Linux"
    printf 'PRESETS=(default)\ndefault_uki="/boot/efi/EFI/Linux/arch-linux.efi"\n' > "${ROOT}/etc/mkinitcpio.d/linux.preset"
    printf '7392810849e348a2aa0eaf6f54cca0c3\n' > "${ROOT}/etc/machine-id"
    printf '#!/bin/sh\necho "x: Linux kernel x86 boot executable bzImage, version %s (a@b)"\n' "$VER" > "${MOCK_BIN}/file"
    chmod +x "${MOCK_BIN}/file"
    local f="${ESP_PATH}/EFI/Linux/arch-linux.efi"
    truncate -s 1024 "$f"
    printf 'MZ' | dd of="$f" conv=notrunc status=none
    printf '\100\0\0\0' | dd of="$f" bs=1 seek=60 conv=notrunc status=none
    printf 'PE\0\0\0\0\1\0' | dd of="$f" bs=1 seek=64 conv=notrunc status=none
    printf '.uname' | dd of="$f" bs=1 seek=88 conv=notrunc status=none
    printf '\16\0\0\0' | dd of="$f" bs=1 seek=96 conv=notrunc status=none
    printf '\0\2\0\0' | dd of="$f" bs=1 seek=108 conv=notrunc status=none
    printf '%s' "$VER" | dd of="$f" bs=1 seek=512 conv=notrunc status=none
}

@test "a UKI-only Arch install writes no .conf entry" {
    arch_uki_only
    cli
    [ -z "$(ls "$CONF_DIR")" ]
    [[ "$output" != *"NO boot entry"* ]]
}

@test "--update removes the entries without an initrd that 0.17.1 wrote on UKI-only Arch" {
    arch_uki_only
    cli
    mkdir -p "$CONF_DIR"
    for v in linux "$VER"; do
        printf 'title      Arch Linux (%s)\nversion    %s\nmachine-id 7392810849e348a2aa0eaf6f54cca0c3\nsort-key   arch\nlinux      /vmlinuz-linux\noptions    root=UUID=abc rw\n' "$v" "$v" > "${CONF_DIR}/arch-${v}.conf"
    done
    cli --update
    [ -z "$(ls "$CONF_DIR")" ]
    [ -f "${ESP_PATH}/EFI/LamBoot/entry-backup/boot-arch-linux.conf.bak" ] \
        || [ -f "${ESP_PATH}/EFI/LamBoot/entry-backup/arch-linux.conf.bak" ]
}

@test "verification calls an entry without the initrd its kernel needs a fault" {
    mkdir -p "$CONF_DIR" "${ROOT}/usr/sbin"
    : > "${ROOT}/usr/sbin/update-initramfs"
    printf 'title Mine\nversion 6.1.0-test\nlinux /boot/vmlinuz-6.1.0-test\noptions root=UUID=abc rw\n' > "${CONF_DIR}/mine.conf"
    cli
    [[ "$output" == *"initrd MISSING"* ]]
    [ "$status" -eq 2 ]
}

@test "--update under --root leaves an entry whose kernel is there as it is" {
    cli
    conf=$(ls "$CONF_DIR"/*.conf)
    printf 'options    nomodeset\n' >> "$conf"
    before=$(sha256sum < "$conf")
    cli --update
    [ "$(sha256sum < "$conf")" = "$before" ]
}

@test "--update writes the entry for a kernel whose initramfs was built after the hook ran" {
    mkdir -p "${ROOT}/usr/sbin"
    : > "${ROOT}/usr/sbin/update-initramfs"
    printf 'root=UUID=abc rw\n' > "${ROOT}/etc/kernel/cmdline"
    cli
    add_kernel 6.2.0-test
    rm "${ROOT}/boot/initrd.img-6.2.0-test"
    cli --update
    [ ! -e "${CONF_DIR}/debian-6.2.0-test.conf" ]
    : > "${ROOT}/boot/initrd.img-6.2.0-test"
    cli --update
    grep -q '^initrd .*initrd.img-6.2.0-test' "${CONF_DIR}/debian-6.2.0-test.conf"
}

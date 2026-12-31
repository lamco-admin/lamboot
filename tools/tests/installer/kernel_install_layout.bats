#!/usr/bin/env bats
#
# systemd's kernel-install with layout=bls (Fedora, say) keeps each kernel as
# $BOOT/ENTRY-TOKEN/VERSION/linux with its initrd beside it. The installer and
# the kernel hook both read it.
#
# flexibility: a missing entry for such a kernel is written again, with its
#   initrds in order, on the volume the files are on.
# security: kernel-install's own entry is never doubled, and neither
#   sdbootutil's files, a rescue image nor a removed kernel's folder gets one.

load helper

MID=7392810849e348a2aa0eaf6f54cca0c3
V=7.3.6-200.fc43.x86_64
W=7.2.1-200.fc43.x86_64

setup() {
    setup_mock_path
    load_installer
    set +u
    ROOT="${BATS_TEST_TMPDIR}/root"
    ESP="${ROOT}/boot/efi"
    mkdir -p "${ESP}/${BLS_DIR}" "${ESP}/${EFI_DIR}" "${ROOT}/etc/kernel" "${ROOT}/usr/sbin"
    : > "${ROOT}/usr/sbin/dracut"
    printf '%s\n' "$MID" > "${ROOT}/etc/machine-id"
    printf 'ID=fedora\n' > "${ROOT}/etc/os-release"
    OPT_ROOT="$ROOT"
    OPT_DRY_RUN=0 OPT_UPDATE=0 OPT_FORCE=0 OPT_JSON=0 PARTIAL_FAILURE=0
    BLS_INSTALL_DIR="${ESP}/${BLS_DIR}" BLS_ON_BOOT=0
    DISTRO_ID=fedora DISTRO_NAME=Fedora ENTRY_TOKEN=fedora
    KERNEL_CMDLINE="root=UUID=0b6d3c1e-1111-2222-3333-444455556666 rw"
    KERNEL_VERSIONS=() KERNEL_PATHS=() INITRD_PATHS=() MANIFEST_ENTRIES=()
}

modules() { mkdir -p "${ROOT}/usr/lib/modules/$1/kernel"; }

# kept VERSION [TOKEN [FILE...]]: A kernel as kernel-install keeps it.
kept() {
    local dir="${ESP}/${2:-$MID}/$1" f
    mkdir -p "$dir"
    printf 'kernel\n' > "${dir}/linux"
    shift; [ $# -eq 0 ] || shift
    [ $# -gt 0 ] || set -- initrd
    for f in "$@"; do [ -z "$f" ] || printf 'x\n' > "${dir}/${f}"; done
    modules "$(basename "$dir")"
}

@test "kernels in kernel-install's layout are found, microcode before the initramfs" {
    kept "$V" "$MID" initrd microcode-1
    discover_kernels
    [ "${KERNEL_VERSIONS[*]}" = "$V" ]
    [ "${KERNEL_PATHS[0]}" = "/boot/efi/${MID}/${V}/linux" ]
    [ "${INITRD_PATHS[0]}" = "/boot/efi/${MID}/${V}/microcode-1"$'\n'"/boot/efi/${MID}/${V}/initrd" ]
}

@test "a version that's in /boot too counts once, from the copy that has an initramfs" {
    kept "$V"
    printf 'kernel\n' > "${ROOT}/boot/vmlinuz-${V}"
    printf 'x\n' > "${ROOT}/boot/initramfs-${V}.img"
    discover_kernels
    [ "${#KERNEL_VERSIONS[@]}" = 1 ]
    [ "${KERNEL_PATHS[0]}" = "/boot/efi/${MID}/${V}/linux" ]
    KERNEL_VERSIONS=() KERNEL_PATHS=() INITRD_PATHS=()
    rm "${ESP}/${MID}/${V}/initrd"
    discover_kernels
    [ "${#KERNEL_VERSIONS[@]}" = 1 ]
    [ "${KERNEL_PATHS[0]}" = "/boot/vmlinuz-${V}" ]
}

@test "the entry token is the file's, else the machine ID, else the os-release ID" {
    kept "$V" fedora
    discover_kernels
    [ "${KERNEL_PATHS[0]}" = "/boot/efi/fedora/${V}/linux" ]
    kept "$W" "$MID"
    KERNEL_VERSIONS=() KERNEL_PATHS=() INITRD_PATHS=()
    discover_kernels
    [ "${KERNEL_VERSIONS[*]}" = "$W" ]
    echo mine > "${ROOT}/etc/kernel/entry-token"
    kept "$V" mine
    KERNEL_VERSIONS=() KERNEL_PATHS=() INITRD_PATHS=()
    discover_kernels
    [ "${KERNEL_PATHS[*]}" = "/boot/efi/mine/${V}/linux" ]
}

@test "sdbootutil's files, a rescue image and a removed kernel's folder give no kernel" {
    kept "$V"
    mkdir -p "${ESP}/${MID}/${W}" "${ESP}/${MID}/0-rescue" "${ESP}/${MID}/6.1.0"
    printf 'k\n' > "${ESP}/${MID}/${W}/linux-0123abcd"
    printf 'k\n' > "${ESP}/${MID}/0-rescue/linux"
    printf 'k\n' > "${ESP}/${MID}/6.1.0/linux"
    printf 'x\n' > "${ESP}/${MID}/6.1.0/initrd"
    discover_kernels
    [ "${KERNEL_VERSIONS[*]}" = "$V" ]
}

@test "the entry goes on the ESP, naming its files there, even with entries kept on /boot" {
    kept "$V" "$MID" initrd microcode-1
    discover_kernels
    BLS_INSTALL_DIR="${ROOT}/boot/${BLS_DIR}" BLS_ON_BOOT=1
    lbq generate_bls_entry 0
    f="${ESP}/${BLS_DIR}/fedora-${V}.conf"
    [ "$(awk '$1 == "linux" { print $2 }' "$f")" = "/${MID}/${V}/linux" ]
    [ "$(awk '$1 == "initrd" { print $2 }' "$f")" = "/${MID}/${V}/microcode-1"$'\n'"/${MID}/${V}/initrd" ]
    [[ "${MANIFEST_ENTRIES[*]}" == *"  ${BLS_DIR}/fedora-${V}.conf" ]]
}

@test "--update writes a missing entry again and doubles none of kernel-install's" {
    OPT_UPDATE=1
    kept "$V"
    kept "$W"
    printf 'title      Fedora\nversion    %s\nmachine-id %s\nlinux      /%s/%s/linux\ninitrd     /%s/%s/initrd\n' \
        "$W" "$MID" "$MID" "$W" "$MID" "$W" > "${ESP}/${BLS_DIR}/${MID}-${W}.conf"
    discover_kernels
    scan_existing_bls
    lbq phase5_generate_bls
    [ -f "${ESP}/${BLS_DIR}/fedora-${V}.conf" ]
    [ ! -e "${ESP}/${BLS_DIR}/fedora-${W}.conf" ]
}

# The hook beside the installer's functions would replace them, so each of its
# runs has a shell of its own.
hook() {
    R="$ROOT" E="$ESP" LAYOUT="${LAYOUT:-}" bash -c '
        source "$1"; shift
        SYSROOT="$R"
        find_esp() { ESP="$E" BLS_DIR="$E/loader/entries"; }
        resolve_bls_dir() { :; }
        refresh_pcrlock() { :; }
        get_kernel_cmdline() { printf "root=UUID=abc rw"; }
        KERNEL_INSTALL_LAYOUT="$LAYOUT"
        "$@"' _ "${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook" "$@"
}

entries() { ls "${ESP}/${BLS_DIR}"; }

@test "the hook leaves the entry to kernel-install's plugin when the layout is bls" {
    kept "$V"
    mkdir -p "${ROOT}/usr/lib/kernel/install.d" "${ROOT}/etc/kernel/install.d"
    echo '#!/bin/sh' > "${ROOT}/usr/lib/kernel/install.d/90-loaderentry.install"
    LAYOUT=bls hook do_add "$V" /usr/lib/modules/"$V"/vmlinuz
    [ -z "$(entries)" ]
    # Masked, so nothing else writes one.
    ln -s /dev/null "${ROOT}/etc/kernel/install.d/90-loaderentry.install"
    LAYOUT=bls hook do_add "$V" /usr/lib/modules/"$V"/vmlinuz
    [ -n "$(entries)" ]
}

@test "the hook names the same files as the installer, and removes that entry" {
    kept "$V" "$MID" initrd microcode-1
    hook do_add "$V"
    f="${ESP}/${BLS_DIR}/fedora-${V}.conf"
    [ "$(awk '$1 == "linux" { print $2 }' "$f")" = "/${MID}/${V}/linux" ]
    [ "$(awk '$1 == "initrd" { print $2 }' "$f")" = "/${MID}/${V}/microcode-1"$'\n'"/${MID}/${V}/initrd" ]
    hook do_remove "$V"
    [ -z "$(entries)" ]
}

@test "the hook writes no second entry beside kernel-install's" {
    kept "$V"
    printf 'title      Fedora\nversion    %s\n' "$V" > "${ESP}/${BLS_DIR}/${MID}-${V}.conf"
    hook do_add "$V"
    [ "$(entries)" = "${MID}-${V}.conf" ]
}

@test "the hook writes no second entry beside the one Fedora's GRUB plugin wrote" {
    modules "$V"
    printf 'k\n' > "${ROOT}/boot/vmlinuz-${V}"
    printf 'x\n' > "${ROOT}/boot/initramfs-${V}.img"
    mkdir -p "${ROOT}/usr/lib/kernel/install.d" "${ROOT}/etc/default"
    echo '#!/usr/bin/bash' > "${ROOT}/usr/lib/kernel/install.d/20-grub.install"
    echo 'GRUB_ENABLE_BLSCFG=true' > "${ROOT}/etc/default/grub"
    printf 'title Fedora Linux\nversion %s\nlinux /vmlinuz-%s\n' "$V" "$V" > "${ESP}/${BLS_DIR}/${MID}-${V}.conf"
    LAYOUT=other hook do_add "$V"
    [ "$(entries)" = "${MID}-${V}.conf" ]
    # A plugin that wrote none leaves it to LamBoot.
    rm "${ESP}/${BLS_DIR}/${MID}-${V}.conf"
    LAYOUT=other hook do_add "$V"
    [ "$(entries)" = "fedora-${V}.conf" ]
}

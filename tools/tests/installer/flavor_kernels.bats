#!/usr/bin/env bats
#
# Kernels whose image carries a package's name (the Arch family, Manjaro's
# series names). The version strings, pkgbase values, /boot names and presets
# are those of the distributions' packages of December 2026.
#
# flexibility: one entry per installed kernel package, titled with its real
#   version, from the installer, the kernel hook and --refresh alike.
# security: entries titled with the package's name are replaced once with a copy
#   kept, and an edited one is left.

bats_require_minimum_version 1.5.0

load cli_helper

HOOK="${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"
MID=7392810849e348a2aa0eaf6f54cca0c3

CACHY=7.3.9-1-cachyos
CACHY_LTS=6.18.68-1-cachyos-lts

setup() {
    cli_setup
    mkdir -p "${ROOT}/usr/lib/kernel/install.d" "${ROOT}/usr/share/libalpm/hooks" "${ROOT}/etc/mkinitcpio.d"
    CONF_DIR="${ESP_PATH}/loader/entries"
    rm "${ROOT}"/boot/vmlinuz-* "${ROOT}"/boot/initrd.img-*
    printf '%s\n' "$MID" > "${ROOT}/etc/machine-id"
    os cachyos CachyOS
}

os() { printf 'ID=%s\nID_LIKE=arch\nPRETTY_NAME="%s"\n' "$1" "$2" > "${ROOT}/etc/os-release"; }

# An x86 setup header naming VERSION.
bzimage() {
    truncate -s 2048 "$1"
    printf '\125\252' | dd of="$1" bs=1 seek=510 conv=notrunc status=none
    printf 'HdrS\017\002' | dd of="$1" bs=1 seek=514 conv=notrunc status=none
    printf '\000\002' | dd of="$1" bs=1 seek=526 conv=notrunc status=none
    printf '%s (builder@host) #1\000' "$2" | dd of="$1" bs=1 seek=1024 conv=notrunc status=none
}

# package PKGBASE VERSION [IMAGE_NAME] — what pacman, then mkinitcpio, leave.
package() {
    local pkg="$1" ver="$2" name="${3:-$1}"
    mkdir -p "${ROOT}/usr/lib/modules/${ver}"
    printf '%s\n' "$pkg" > "${ROOT}/usr/lib/modules/${ver}/pkgbase"
    [ "$name" = "$pkg" ] || printf '%s\n' "$name" > "${ROOT}/usr/lib/modules/${ver}/kernelbase"
    bzimage "${ROOT}/usr/lib/modules/${ver}/vmlinuz" "$ver"
    cp "${ROOT}/usr/lib/modules/${ver}/vmlinuz" "${ROOT}/boot/vmlinuz-${name}"
    : > "${ROOT}/boot/initramfs-${name}.img"
    printf 'ALL_kver="/boot/vmlinuz-%s"\nPRESETS=(%s)\ndefault_image="/boot/initramfs-%s.img"\n' \
        "$name" "'default'" "$name" > "${ROOT}/etc/mkinitcpio.d/${pkg}.preset"
}

remove_package() {
    local ver="$2" name="${3:-$1}"
    rm -r "${ROOT}/usr/lib/modules/${ver}"
    rm "${ROOT}/boot/vmlinuz-${name}" "${ROOT}/boot/initramfs-${name}.img" "${ROOT}/etc/mkinitcpio.d/$1.preset"
}

field() { awk -v k="$2" '$1 == k { sub(/^[^ ]+ +/, ""); print }' "${CONF_DIR}/$1.conf"; }
entries() { (cd "$CONF_DIR" && ls ./*.conf | sed 's,^\./,,; s,\.conf$,,' | tr '\n' ' '); }

# check_entry ID TITLE VERSION IMAGE_NAME
check_entry() {
    local id="$1-$3"
    [ "$(field "$id" title)" = "$2 ($3)" ]
    [ "$(field "$id" version)" = "$3" ]
    [ "$(field "$id" sort-key)" = "$1" ]
    [ "$(field "$id" machine-id)" = "$MID" ]
    [ "$(field "$id" linux)" = "/boot/vmlinuz-$4" ]
    [[ "$(field "$id" initrd)" == *"/boot/initramfs-$4.img" ]]
}

@test "CachyOS: every flavor gets its real version, image and initramfs" {
    package linux-cachyos "$CACHY"
    package linux-cachyos-lts "$CACHY_LTS"
    package linux-cachyos-bore 7.3.9-1-cachyos-bore
    package linux-cachyos-eevdf 7.3.9-1-cachyos-eevdf
    cli
    [ "$(ls "$CONF_DIR" | wc -l)" -eq 4 ]
    check_entry cachyos CachyOS "$CACHY" linux-cachyos
    check_entry cachyos CachyOS "$CACHY_LTS" linux-cachyos-lts
    check_entry cachyos CachyOS 7.3.9-1-cachyos-bore linux-cachyos-bore
    check_entry cachyos CachyOS 7.3.9-1-cachyos-eevdf linux-cachyos-eevdf
}

@test "Arch: linux, lts, zen, hardened, rt and rt-lts" {
    os arch "Arch Linux"
    package linux 7.3.11-arch1-2
    package linux-lts 6.18.71-2-lts
    package linux-zen 7.3.11-zen1-2-zen
    package linux-hardened 7.3.11-hardened1-1-hardened
    package linux-rt 7.3.11-rt2-arch1-2-rt
    package linux-rt-lts 6.18.71-rt10-arch1-2-rt-lts
    cli
    [ "$(ls "$CONF_DIR" | wc -l)" -eq 6 ]
    check_entry arch "Arch Linux" 7.3.11-arch1-2 linux
    check_entry arch "Arch Linux" 6.18.71-2-lts linux-lts
    check_entry arch "Arch Linux" 7.3.11-zen1-2-zen linux-zen
    check_entry arch "Arch Linux" 7.3.11-hardened1-1-hardened linux-hardened
    check_entry arch "Arch Linux" 7.3.11-rt2-arch1-2-rt linux-rt
    check_entry arch "Arch Linux" 6.18.71-rt10-arch1-2-rt-lts linux-rt-lts
}

@test "Manjaro: images named after the series, presets after the package" {
    os manjaro "Manjaro Linux"
    package linux612 6.12.122-1-MANJARO 6.12-x86_64
    package linux74 7.4.0-rc7-1-MANJARO 7.4-x86_64
    cli
    [ "$(ls "$CONF_DIR" | wc -l)" -eq 2 ]
    check_entry manjaro "Manjaro Linux" 6.12.122-1-MANJARO 6.12-x86_64
    check_entry manjaro "Manjaro Linux" 7.4.0-rc7-1-MANJARO 7.4-x86_64
}

@test "EndeavourOS and Garuda: dracut's names, with no preset" {
    local id name
    for id in endeavouros garuda; do
        os "$id" "$id"
        package linux-zen 7.3.11-zen1-2-zen
        package linux-lts 6.18.71-2-lts
        rm "${ROOT}"/etc/mkinitcpio.d/*
        : > "${ROOT}/boot/initramfs-linux-zen-fallback.img"
        cli
        check_entry "$id" "$id" 7.3.11-zen1-2-zen linux-zen
        check_entry "$id" "$id" 6.18.71-2-lts linux-lts
        rm "${CONF_DIR}"/*.conf
    done
}

@test "the microcode beside the image comes before the initramfs" {
    package linux-cachyos "$CACHY"
    : > "${ROOT}/boot/intel-ucode.img"
    : > "${ROOT}/boot/amd-ucode.img"
    cli
    [ "$(field "cachyos-$CACHY" initrd | tr '\n' ' ')" = "/boot/intel-ucode.img /boot/amd-ucode.img /boot/initramfs-linux-cachyos.img " ]
}

@test "Alpine: vmlinuz-lts, with no pkgbase, goes by the image's version" {
    os alpine "Alpine Linux"
    bzimage "${ROOT}/boot/vmlinuz-lts" 6.18.8-0-lts
    : > "${ROOT}/boot/initramfs-lts"
    cli
    [ "$(entries)" = "alpine-6.18.8-0-lts " ]
    [ "$(field alpine-6.18.8-0-lts initrd)" = /boot/initramfs-lts ]
}

@test "a Fedora rescue image keeps its own name as its version" {
    mkdir -p "${ROOT}/usr/lib/modules/6.17.1-300.fc43.x86_64"
    bzimage "${ROOT}/boot/vmlinuz-0-rescue-${MID}" 6.17.1-300.fc43.x86_64
    load_installer
    [ "$(image_kernel_version "$ROOT" "${ROOT}/boot/vmlinuz-0-rescue-${MID}")" = "0-rescue-${MID}" ]
}

# What 0.17 wrote for a flavor kernel: The package's name as the version.
old_entry() {
    local f="${CONF_DIR}/cachyos-$1.conf"
    printf '# Written by lamboot-install\ntitle      CachyOS (%s)\nversion    %s\nmachine-id %s\nsort-key   cachyos\nlinux      /boot/vmlinuz-%s\ninitrd     /boot/initramfs-%s.img\noptions    root=UUID=abc rw\n' \
        "$1" "$1" "$MID" "$1" "$1" > "$f"
    printf 'sha256:%s  loader/entries/cachyos-%s.conf\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$1" \
        >> "${ESP_PATH}/EFI/LamBoot/.install-manifest"
}

old_install() {
    package linux-cachyos "$CACHY"
    package linux-cachyos-lts "$CACHY_LTS"
    cli
    rm "$CONF_DIR"/*.conf
    sed -i '/loader\/entries/d' "${ESP_PATH}/EFI/LamBoot/.install-manifest"
    old_entry linux-cachyos
    old_entry linux-cachyos-lts
}

backups() { ls "${ESP_PATH}/EFI/LamBoot/entry-backup" 2>/dev/null | wc -l; }

@test "--update replaces the entries titled with a package's name, once, with copies" {
    old_install
    cli --update
    [ "$(entries)" = "cachyos-$CACHY_LTS cachyos-$CACHY " ]
    check_entry cachyos CachyOS "$CACHY" linux-cachyos
    [ "$(backups)" -eq 2 ]
    cli --update
    [ "$(entries)" = "cachyos-$CACHY_LTS cachyos-$CACHY " ]
    [ "$(backups)" -eq 2 ]
}

@test "--update leaves an edited old entry, saying so, on every run" {
    old_install
    printf 'options    nomodeset\n' >> "${CONF_DIR}/cachyos-linux-cachyos.conf"
    cli --update
    [[ "$output" == *"cachyos-linux-cachyos.conf is an older entry"*"edited"* ]]
    cli --update
    [[ "$output" == *"edited since LamBoot wrote it"* ]]
    [ -f "${CONF_DIR}/cachyos-linux-cachyos.conf" ]
    [ ! -e "${CONF_DIR}/cachyos-linux-cachyos-lts.conf" ]
}

@test "a kernel upgrade and then a removal leave one entry per installed package" {
    package linux-cachyos "$CACHY"
    package linux-cachyos-lts "$CACHY_LTS"
    cli
    remove_package linux-cachyos "$CACHY"
    package linux-cachyos 7.3.10-1-cachyos
    cli --update
    [ "$(entries)" = "cachyos-$CACHY_LTS cachyos-7.3.10-1-cachyos " ]
    remove_package linux-cachyos-lts "$CACHY_LTS"
    cli --update
    [ "$(entries)" = "cachyos-7.3.10-1-cachyos " ]
}

@test "a UKI-only flavor gets no .conf entry" {
    package linux-cachyos "$CACHY"
    printf 'ALL_kver="/boot/vmlinuz-linux-cachyos"\nPRESETS=(%s)\ndefault_uki="/boot/efi/EFI/Linux/arch-linux-cachyos.efi"\n' \
        "'default'" > "${ROOT}/etc/mkinitcpio.d/linux-cachyos.preset"
    rm "${ROOT}/boot/initramfs-linux-cachyos.img"
    cli
    [ -z "$(ls "$CONF_DIR" 2>/dev/null)" ]
}

# run_hook ACTION VERSION [IMAGE] — the hook against the fake root.
run_hook() {
    bash -c '
        source "$1"; SYSROOT="$2"
        eval "find_esp() { ESP=\"$3\"; BLS_DIR=\"$3/loader/entries\"; }"
        resolve_bls_dir() { :; }
        refresh_pcrlock() { :; }
        boot_path_prefix() { printf /boot; }
        get_kernel_cmdline() { printf "%s" "$CMDLINE"; }
        if [ "$4" = add ]; then do_add "$5" "${6:-}"; else do_remove "$5"; fi
    ' _ "$HOOK" "$ROOT" "$ESP_PATH" "$@"
}

@test "the hook writes the installer's entry, from kernel-install's staging image or none" {
    package linux-cachyos "$CACHY"
    package linux612 6.12.122-1-MANJARO 6.12-x86_64
    : > "${ROOT}/boot/amd-ucode.img"
    cli
    local ver id
    for ver in "$CACHY" 6.12.122-1-MANJARO; do
        id="cachyos-$ver"
        cp "${CONF_DIR}/${id}.conf" "${BATS_TEST_TMPDIR}/installer.conf"
        CMDLINE=$(field "$id" options)
        export CMDLINE
        rm "${CONF_DIR}/${id}.conf"
        run_hook add "$ver" "${ROOT}/usr/lib/modules/${ver}/vmlinuz"
        diff <(tail -n +2 "${BATS_TEST_TMPDIR}/installer.conf") <(tail -n +2 "${CONF_DIR}/${id}.conf")
        rm "${CONF_DIR}/${id}.conf"
        run_hook add "$ver"
        [ -f "${CONF_DIR}/${id}.conf" ]
        run_hook remove "$ver"
        [ ! -e "${CONF_DIR}/${id}.conf" ]
    done
}

@test "the hook writes nothing from a /boot copy that is still the old kernel" {
    package linux-cachyos "$CACHY"
    mkdir -p "${ROOT}/usr/lib/modules/7.3.10-1-cachyos" "$CONF_DIR"
    printf 'linux-cachyos\n' > "${ROOT}/usr/lib/modules/7.3.10-1-cachyos/pkgbase"
    bzimage "${ROOT}/usr/lib/modules/7.3.10-1-cachyos/vmlinuz" 7.3.10-1-cachyos
    CMDLINE="root=UUID=abc rw" run_hook add 7.3.10-1-cachyos "${ROOT}/usr/lib/modules/7.3.10-1-cachyos/vmlinuz" || true
    [ -z "$(ls "$CONF_DIR")" ]
}

@test "--refresh lists real versions, and keeps the entries of flavor kernels" {
    package linux-cachyos "$CACHY"
    package linux-cachyos-lts "$CACHY_LTS"
    load_installer
    OPT_ROOT="$ROOT" OPT_DRY_RUN=0
    [ "$(proxmox_list_kernels | tr '\n' ' ')" = "$CACHY $CACHY_LTS " ]
    mkdir -p "$CONF_DIR"
    printf 'version %s\n' "$CACHY" > "${CONF_DIR}/a.conf"
    printf 'version 6.0.0-gone\n' > "${CONF_DIR}/b.conf"
    proxmox_prune_removed_esp_entries
    [ -f "${CONF_DIR}/a.conf" ]
    [ ! -e "${CONF_DIR}/b.conf" ]
}

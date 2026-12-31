#!/usr/bin/env bats
#
# A CachyOS installed with Limine and limine-mkinitcpio-hook 1.41: Kernels in
# /boot/MACHINE_ID/PACKAGE, the ESP at /boot, and the images the system was
# installed with left in /boot, never written again.
#
# flexibility: one entry per package, on the kernel Limine keeps current, with
#   the command line and microcode Limine gives it.
# security: no entry starts a left-over copy, and snapshot kernels aren't listed.

bats_require_minimum_version 1.5.0

load cli_helper

HOOK="${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"
MID=7392810849e348a2aa0eaf6f54cca0c3
OLD=7.3.8-1-cachyos
NEW=7.3.9-1-cachyos
LTS=6.18.68-1-cachyos-lts

setup() {
    cli_setup
    ESP_PATH="${ROOT}/boot"
    CONF_DIR="${ESP_PATH}/loader/entries"
    mkdir -p "${ESP_PATH}/EFI" "${ROOT}/usr/share/libalpm/hooks" "${ROOT}/usr/share/libalpm/scripts" \
        "${ROOT}/etc/mkinitcpio.d" "${ROOT}/etc/default" "${ROOT}/usr/lib/kernel/install.d" \
        "${ESP_PATH}/${MID}/limine_history"
    : > "${ROOT}/usr/share/libalpm/scripts/limine-mkinitcpio-install"
    rm "${ROOT}"/boot/vmlinuz-* "${ROOT}"/boot/initrd.img-* "${ROOT}/etc/kernel-cmdline"
    printf '%s\n' "$MID" > "${ROOT}/etc/machine-id"
    printf 'ID=cachyos\nID_LIKE=arch\nPRETTY_NAME="CachyOS"\n' > "${ROOT}/etc/os-release"
    printf 'ESP_PATH="/boot"\nKERNEL_CMDLINE[default]+="quiet nowatchdog splash rw rootflags=subvol=/@ root=UUID=abc"\n' \
        > "${ROOT}/etc/default/limine"
    : > "${ESP_PATH}/${MID}/limine_history/vmlinuz_sha256_0123"
    # What the installer of the distribution left, one release behind.
    modules linux-cachyos "$NEW"
    modules linux-cachyos-lts "$LTS"
    stale linux-cachyos "$OLD"
    stale linux-cachyos-lts "$LTS"
    limine_kernel linux-cachyos "$NEW"
    limine_kernel linux-cachyos-lts "$LTS"
}

bzimage() {
    truncate -s 2048 "$1"
    printf '\125\252' | dd of="$1" bs=1 seek=510 conv=notrunc status=none
    printf 'HdrS\017\002' | dd of="$1" bs=1 seek=514 conv=notrunc status=none
    printf '\000\002' | dd of="$1" bs=1 seek=526 conv=notrunc status=none
    printf '%s (builder@host) #1\000' "$2" | dd of="$1" bs=1 seek=1024 conv=notrunc status=none
}

modules() {
    mkdir -p "${ROOT}/usr/lib/modules/$2/kernel"
    printf '%s\n' "$1" > "${ROOT}/usr/lib/modules/$2/pkgbase"
    : > "${ROOT}/usr/lib/modules/$2/modules.builtin"
    bzimage "${ROOT}/usr/lib/modules/$2/vmlinuz" "$2"
    printf 'ALL_kver="/boot/vmlinuz-%s"\nPRESETS=(%s)\ndefault_image="/boot/initramfs-%s.img"\n' \
        "$1" "'default'" "$1" > "${ROOT}/etc/mkinitcpio.d/$1.preset"
}

stale() {
    bzimage "${ROOT}/boot/vmlinuz-$1" "$2"
    : > "${ROOT}/boot/initramfs-$1.img"
}

limine_kernel() {
    mkdir -p "${ESP_PATH}/${MID}/$1"
    bzimage "${ESP_PATH}/${MID}/$1/vmlinuz" "$2"
    : > "${ESP_PATH}/${MID}/$1/initramfs"
}

field() { awk -v k="$2" '$1 == k { sub(/^[^ ]+ +/, ""); print }' "${CONF_DIR}/$1.conf"; }
entries() { (cd "$CONF_DIR" && ls ./*.conf | sed 's,^\./,,; s,\.conf$,,' | tr '\n' ' '); }

check_entry() {
    [ "$(field "cachyos-$2" version)" = "$2" ]
    [ "$(field "cachyos-$2" linux)" = "/${MID}/$1/vmlinuz" ]
    [ "$(field "cachyos-$2" initrd)" = "/${MID}/$1/initramfs" ]
}

@test "the kernels Limine keeps get the entries, and the left-over copies none" {
    cli
    [ "$(entries)" = "cachyos-$LTS cachyos-$NEW " ]
    check_entry linux-cachyos "$NEW"
    check_entry linux-cachyos-lts "$LTS"
    [[ "$(field "cachyos-$NEW" options)" == *"rootflags=subvol=/@ root=UUID=abc"* ]]
    # With the ESP at /boot, one directory has two names.
    [[ "$output" == *"2 BLS entries (0 with problems)"* ]]
}

@test "initrd= in Limine's command line becomes initrd lines, before the initramfs" {
    printf 'KERNEL_CMDLINE[default]+="initrd=/amd-ucode.img"\n' >> "${ROOT}/etc/default/limine"
    : > "${ESP_PATH}/amd-ucode.img"
    : > "${ESP_PATH}/intel-ucode.img"
    cli
    [ "$(field "cachyos-$NEW" initrd | tr '\n' ' ')" = "/amd-ucode.img /${MID}/linux-cachyos/initramfs " ]
    [[ "$(field "cachyos-$NEW" options)" != *initrd=* ]]
}

@test "the command line is read as limine-entry-tool reads it" {
    mkdir -p "${ROOT}/etc/limine-entry-tool.d"
    printf 'KERNEL_CMDLINE[default]=dropped\n' > "${ROOT}/etc/limine-entry-tool.d/a.conf"
    printf 'KERNEL_CMDLINE=root=UUID=abc\nKERNEL_CMDLINE[default] += "rw"\n# KERNEL_CMDLINE+=no\nKERNEL_CMDLINE["linux-cachyos-lts"]=root=UUID=lts\n' \
        > "${ROOT}/etc/default/limine"
    # In a child shell: The installer's run() would replace bats' own.
    read_line() { bash -c 'source "$1"; limine_cmdline "$2" "$3"' _ "$LAMBOOT_INSTALL" "$ROOT" "$1"; }
    [ "$(read_line linux-cachyos)" = "rw root=UUID=abc" ]
    [ "$(read_line linux-cachyos-lts)" = root=UUID=lts ]
    cli
    [[ "$(field "cachyos-$LTS" options)" == "root=UUID=lts"* ]]
}

# What LamBoot 0.17 and earlier builds wrote for the images in /boot.
old_entry() {
    local f="${CONF_DIR}/cachyos-$2.conf"
    printf '# Written by lamboot-install\ntitle      CachyOS (%s)\nversion    %s\nmachine-id %s\nsort-key   cachyos\nlinux      /vmlinuz-%s\ninitrd     /initramfs-%s.img\noptions    root=UUID=abc rw\n' \
        "$2" "$2" "$MID" "$1" "$1" > "$f"
    printf 'sha256:%s  loader/entries/cachyos-%s.conf\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$2" \
        >> "${ESP_PATH}/EFI/LamBoot/.install-manifest"
}

old_install() {
    cli
    rm "$CONF_DIR"/*.conf
    sed -i '/loader\/entries/d' "${ESP_PATH}/EFI/LamBoot/.install-manifest"
    old_entry linux-cachyos "$OLD"
    old_entry linux-cachyos-lts "$LTS"
}

@test "--update replaces entries on the left-over copies, the same version's too" {
    old_install
    cli --update
    [ "$(entries)" = "cachyos-$LTS cachyos-$NEW " ]
    check_entry linux-cachyos "$NEW"
    check_entry linux-cachyos-lts "$LTS"
    [ "$(ls "${ESP_PATH}/EFI/LamBoot/entry-backup" | wc -l)" -eq 2 ]
}

@test "an update, a removal and a rebuilt initramfs leave the entries right" {
    cli
    rm -r "${ROOT}/usr/lib/modules/${NEW}"
    modules linux-cachyos 7.3.10-1-cachyos
    limine_kernel linux-cachyos 7.3.10-1-cachyos
    cli --update
    [ "$(entries)" = "cachyos-$LTS cachyos-7.3.10-1-cachyos " ]
    check_entry linux-cachyos 7.3.10-1-cachyos
    cp "${CONF_DIR}/cachyos-$LTS.conf" "${BATS_TEST_TMPDIR}/lts"
    echo rebuilt > "${ESP_PATH}/${MID}/linux-cachyos-lts/initramfs"
    cli_bare --root "$ROOT" --esp "$ESP_PATH" --no-prompt --update
    cmp "${BATS_TEST_TMPDIR}/lts" "${CONF_DIR}/cachyos-$LTS.conf"
    rm -r "${ROOT}/usr/lib/modules/${LTS}" "${ESP_PATH}/${MID}/linux-cachyos-lts" \
        "${ROOT}/boot/vmlinuz-linux-cachyos-lts" "${ROOT}/etc/mkinitcpio.d/linux-cachyos-lts.preset"
    cli --update
    [ "$(entries)" = "cachyos-7.3.10-1-cachyos " ]
}

@test "without Limine's hook, a kernel whose modules are gone still gets no entry" {
    rm "${ROOT}/usr/share/libalpm/scripts/limine-mkinitcpio-install"
    cli
    [ "$(entries)" = "cachyos-$LTS " ]
    [[ "$output" == *"$OLD, which has no modules installed"* ]]
}

@test "--update takes away an entry whose kernel's modules are gone" {
    rm "${ROOT}/usr/share/libalpm/scripts/limine-mkinitcpio-install"
    old_install
    cli --update
    [ "$(entries)" = "cachyos-$LTS " ]
    [[ "$output" == *"has no modules installed"* ]]
}

run_hook() {
    bash -c '
        source "$1"; SYSROOT="$2"
        eval "find_esp() { ESP=\"$2/boot\"; BLS_DIR=\"$2/boot/loader/entries\"; }"
        resolve_bls_dir() { :; }
        refresh_pcrlock() { :; }
        boot_path_prefix() { :; }
        in_foreign_root() { return 0; }
        do_add "$3" "${4:-}"
    ' _ "$HOOK" "$ROOT" "$@"
}

@test "the hook writes the installer's entry for Limine's kernel" {
    printf 'KERNEL_CMDLINE[default]+="initrd=/amd-ucode.img"\n' >> "${ROOT}/etc/default/limine"
    : > "${ESP_PATH}/amd-ucode.img"
    cli
    cp "${CONF_DIR}/cachyos-$NEW.conf" "${BATS_TEST_TMPDIR}/installer.conf"
    rm "${CONF_DIR}/cachyos-$NEW.conf"
    run_hook "$NEW" "${ROOT}/usr/lib/modules/${NEW}/vmlinuz"
    diff <(tail -n +2 "${BATS_TEST_TMPDIR}/installer.conf") <(tail -n +2 "${CONF_DIR}/cachyos-$NEW.conf")
}

@test "the hook writes nothing from a left-over copy before Limine has copied" {
    mkdir -p "$CONF_DIR"
    rm -r "${ESP_PATH:?}/${MID}/linux-cachyos"
    limine_kernel linux-cachyos 7.3.7-1-cachyos
    run_hook "$NEW" "${ROOT}/usr/lib/modules/${NEW}/vmlinuz"
    [ -z "$(ls "$CONF_DIR")" ]
}

@test "--refresh lists the kernels Limine keeps and no left-over one" {
    load_installer
    OPT_ROOT="$ROOT"
    [ "$(proxmox_list_kernels | tr '\n' ' ')" = "$NEW $LTS " ]
}

le() { local v=$1 n=$2; while (( n-- )); do printf "\\$(printf '%03o' $(( v & 255 )))"; v=$(( v >> 8 )); done; }

# A PE with one .uname section.
make_uki() {
    truncate -s 1024 "$1"
    put() { dd of="$2" bs=1 seek="$1" conv=notrunc status=none; }
    printf 'MZ' | put 0 "$1"
    le 64 4 | put 60 "$1"
    printf 'PE' | put 64 "$1"
    le 1 2 | put 70 "$1"
    printf '.uname' | put 88 "$1"
    le "${#2}" 4 | put 96 "$1"
    le 512 4 | put 108 "$1"
    printf '%s' "$2" | put 512 "$1"
}

@test "with Limine's UKIs there's no .conf entry, from the left-over copy either" {
    rm -r "${ESP_PATH:?}/${MID}"
    stale linux-cachyos "$NEW"
    mkdir -p "${ESP_PATH}/EFI/Linux"
    make_uki "${ESP_PATH}/EFI/Linux/${MID}_linux-cachyos.efi" "$NEW"
    make_uki "${ESP_PATH}/EFI/Linux/${MID}_linux-cachyos-lts.efi" "$LTS"
    cli
    [ -z "$(ls "$CONF_DIR" 2>/dev/null)" ]
}

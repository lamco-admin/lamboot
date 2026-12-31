#!/usr/bin/env bats
#
# The installer never writes an entry that can't boot, verification calls a
# missing initrd a fault, and --update repairs what LamBoot's own writers got
# wrong in entries already on disk (no initrd on UKI-only Arch, the 0.17 hook's
# lost command line, older titles for vmlinuz-linux).
#
# flexibility: a kernel that needs no initramfs still gets its entry, and each
#   broken entry of ours is repaired or removed with a copy kept.
# security: an entry anyone else wrote is never touched, an edited one is left,
#   a second run changes nothing and --dry-run writes nothing.

load helper

MID=7392810849e348a2aa0eaf6f54cca0c3
OLD=6.11.1-arch1-1
NEW=6.12.4-arch1-1
UUID=0b6d3c1e-1111-2222-3333-444455556666

setup() {
    setup_mock_path
    load_installer
    set +u
    ROOT="${BATS_TEST_TMPDIR}/root"
    ESP="${ROOT}/boot"
    mkdir -p "${ESP}/${BLS_DIR}" "${ESP}/${EFI_DIR}" "${ESP}/EFI/Linux" "${ROOT}/etc/mkinitcpio.d" "${ROOT}/etc/kernel"
    printf '%s\n' "$MID" > "${ROOT}/etc/machine-id"
    OPT_ROOT="$ROOT"
    OPT_DRY_RUN=0 OPT_UPDATE=1 OPT_FORCE=0 OPT_JSON=0 PARTIAL_FAILURE=0
    BLS_INSTALL_DIR="${ESP}/${BLS_DIR}" BLS_ON_BOOT=0
    DISTRO_ID=arch DISTRO_NAME="Arch Linux" ENTRY_TOKEN=arch
    KERNEL_CMDLINE_PATH="${ROOT}/etc/kernel/cmdline"
    KERNEL_CMDLINE="root=UUID=${UUID} rw"
    KERNEL_VERSIONS=("$NEW") KERNEL_PATHS=(/boot/vmlinuz-linux) INITRD_PATHS=("")
    MANIFEST_ENTRIES=()
    printf 'kernel\n' > "${ESP}/vmlinuz-linux"
    printf '#!/bin/sh\necho "x: Linux kernel x86 boot executable bzImage, version %s (a@b)"\n' "$NEW" > "${MOCK_BIN}/file"
    chmod +x "${MOCK_BIN}/file"
}

preset() {
    local f="${ROOT}/etc/mkinitcpio.d/linux.preset"
    if [ "$1" = uki ]; then
        printf 'ALL_kver="/boot/vmlinuz-linux"\nPRESETS=(default)\n#default_image="/boot/initramfs-linux.img"\ndefault_uki="/efi/EFI/Linux/arch-linux.efi"\n' > "$f"
    else
        printf 'default_image="/boot/initramfs-linux.img"\n' > "$f"
    fi
}

le() { local v=$1 n=$2; while (( n-- )); do printf "\\$(printf '%03o' $(( v & 255 )))"; v=$(( v >> 8 )); done; }

# A PE with one .uname section.
make_uki() {
    local f="$1" ver="$2"
    truncate -s 1024 "$f"
    put() { dd of="$f" bs=1 seek="$1" conv=notrunc status=none; }
    printf 'MZ' | put 0
    le 64 4 | put 60
    printf 'PE' | put 64
    le 1 2 | put 70
    le 0 2 | put 84
    printf '.uname' | put 88
    le "${#ver}" 4 | put 96
    le 512 4 | put 108
    printf '%s' "$ver" | put 512
}

# What the installer wrote up to 0.17.1: No mark, and no initrd on UKI-only.
old_entry() {
    local name="$1" ver="$2" initrd="${3-}"
    {
        printf 'title      Arch Linux (%s)\nversion    %s\nmachine-id %s\nsort-key   arch\nlinux      /vmlinuz-linux\n' "$ver" "$ver" "$MID"
        [ -z "$initrd" ] || printf 'initrd     %s\n' "$initrd"
        printf 'options    root=UUID=%s rw\n' "$UUID"
    } > "${ESP}/${BLS_DIR}/${name}.conf"
}

entries() { ls "${ESP}/${BLS_DIR}"; }
tree_sum() { find "$ESP" -type f -exec sha256sum {} + | sort | sha256sum; }

@test "a UKI-only kernel gets no .conf entry" {
    preset uki
    make_uki "${ESP}/EFI/Linux/arch-linux.efi" "$NEW"
    lbq generate_bls_entry 0
    [ -z "$(entries)" ]
}

@test "a kernel that needs an initramfs and has none gets no entry, UKI or not" {
    preset image
    lbq generate_bls_entry 0
    [ -z "$(entries)" ]
    [ "$PARTIAL_FAILURE" = 1 ]
}

@test "a self-built kernel with a root it can find needs no initramfs" {
    KERNEL_CMDLINE="root=PARTUUID=abcd rw"
    lbq generate_bls_entry 0
    [ "$(entries)" = "arch-${NEW}.conf" ]
    ! grep -q '^initrd' "${ESP}/${BLS_DIR}/arch-${NEW}.conf"
}

@test "/etc/lamboot/no-initrd lets a kernel start without one" {
    preset image
    mkdir -p "${ROOT}/etc/lamboot"
    echo linux > "${ROOT}/etc/lamboot/no-initrd"
    lbq generate_bls_entry 0
    [ "$(entries)" = "arch-${NEW}.conf" ]
}

@test "a written entry is marked as the installer's" {
    preset image
    : > "${ESP}/initramfs-linux.img"
    lbq generate_bls_entry 0
    [ "$(head -n 1 "${ESP}/${BLS_DIR}/arch-${NEW}.conf")" = "# Written by lamboot-install" ]
    [ "$(lamboot_entry_writer "${ESP}/${BLS_DIR}/arch-${NEW}.conf")" = installer ]
}

@test "verification calls a missing initrd a fault" {
    preset image
    old_entry "arch-${NEW}" "$NEW"
    VERIFY_UNBOOTABLE=0
    lbq verify_bls_entry "${ESP}/${BLS_DIR}/arch-${NEW}.conf"
    [ "$status" -ne 0 ]
    [ "$VERIFY_UNBOOTABLE" = 1 ]
}

@test "verification counts microcode alone as no initrd" {
    preset image
    : > "${ESP}/intel-ucode.img"
    old_entry "arch-${NEW}" "$NEW" /intel-ucode.img
    VERIFY_UNBOOTABLE=0
    lbq verify_bls_entry "${ESP}/${BLS_DIR}/arch-${NEW}.conf"
    [ "$status" -ne 0 ]
}

@test "repair removes UKI-only entries, keeps copies, and a second run changes nothing" {
    preset uki
    make_uki "${ESP}/EFI/Linux/arch-linux.efi" "$NEW"
    old_entry arch-linux linux
    old_entry "arch-${NEW}" "$NEW"
    lbq repair_lamboot_entries
    [ -z "$(entries)" ]
    [ -f "${ESP}/${EFI_DIR}/entry-backup/arch-linux.conf.bak" ]
    [ -f "${ESP}/${EFI_DIR}/entry-backup/arch-${NEW}.conf.bak" ]
    before=$(tree_sum)
    lbq repair_lamboot_entries
    [ "$(tree_sum)" = "$before" ]
}

@test "repair adds the initramfs that is on disk" {
    preset image
    : > "${ESP}/initramfs-linux.img"
    old_entry "arch-${NEW}" "$NEW"
    lbq repair_lamboot_entries
    grep -qx 'initrd     /initramfs-linux.img' "${ESP}/${BLS_DIR}/arch-${NEW}.conf"
    before=$(tree_sum)
    lbq repair_lamboot_entries
    [ "$(tree_sum)" = "$before" ]
}

@test "repair reports and changes nothing with neither initramfs nor UKI" {
    preset image
    old_entry "arch-${NEW}" "$NEW"
    before=$(tree_sum)
    lbq repair_lamboot_entries
    [ "$(tree_sum)" = "$before" ]
    [ "$PARTIAL_FAILURE" = 1 ]
}

# Fedora with layout=bls after a kernel update under 0.17: kernel-install's
# complete entry, and beside it the hook's without an initrd.
hook_entry_beside() {
    mkdir -p "${ROOT}/lib/modules/${NEW}" "${ESP}/${MID}/${NEW}"
    printf 'kernel\n' | tee "${ROOT}/lib/modules/${NEW}/vmlinuz" > "${ESP}/${MID}/${NEW}/linux"
    printf 'initrd\n' > "${ESP}/${MID}/${NEW}/initrd"
    printf '# Written by lamboot-kernel-hook\ntitle      Fedora (%s)\nversion    %s\nmachine-id %s\nsort-key   fedora\nlinux      /lib/modules/%s/vmlinuz\noptions    root=UUID=%s ro\n' \
        "$NEW" "$NEW" "$MID" "$NEW" "$UUID" > "${ESP}/${BLS_DIR}/fedora-${NEW}.conf"
    printf '# File created by 90-loaderentry.install\ntitle      Fedora\nversion    %s\nmachine-id %s\noptions    root=UUID=%s ro\nlinux      /%s/%s/linux\n%s' \
        "$NEW" "$MID" "$UUID" "$MID" "$NEW" "${1-initrd     /${MID}/${NEW}/initrd
}" > "${ESP}/${BLS_DIR}/${MID}-${NEW}.conf"
}

@test "repair removes an entry without an initrd beside another tool's complete one" {
    hook_entry_beside
    lbq repair_lamboot_entries
    [ "$(entries)" = "${MID}-${NEW}.conf" ]
    [ -f "${ESP}/${EFI_DIR}/entry-backup/fedora-${NEW}.conf.bak" ]
    [ "$PARTIAL_FAILURE" = 0 ]
}

@test "repair keeps it, and warns, when the other entry couldn't start either" {
    hook_entry_beside ''
    lbq repair_lamboot_entries
    [ -f "${ESP}/${BLS_DIR}/fedora-${NEW}.conf" ]
    [ "$PARTIAL_FAILURE" = 1 ]
    PARTIAL_FAILURE=0
    hook_entry_beside
    rm "${ESP}/${MID}/${NEW}/initrd"
    lbq repair_lamboot_entries
    [ -f "${ESP}/${BLS_DIR}/fedora-${NEW}.conf" ]
    [ "$PARTIAL_FAILURE" = 1 ]
}

@test "another machine's, a rescue image's or another kernel's entry doesn't count as one that starts it" {
    local good="${ESP}/${BLS_DIR}/${MID}-${NEW}.conf"
    hook_entry_beside
    sed -i "s/^machine-id .*/machine-id 0123456789abcdef0123456789abcdef/" "$good"
    lbq repair_lamboot_entries
    [ -f "${ESP}/${BLS_DIR}/fedora-${NEW}.conf" ]
    hook_entry_beside
    mkdir -p "${ESP}/${MID}/0-rescue"
    cp "${ESP}/${MID}/${NEW}/linux" "${ESP}/${MID}/${NEW}/initrd" "${ESP}/${MID}/0-rescue/"
    sed -i "s|/${MID}/${NEW}/|/${MID}/0-rescue/|" "$good"
    lbq repair_lamboot_entries
    [ -f "${ESP}/${BLS_DIR}/fedora-${NEW}.conf" ]
    hook_entry_beside
    sed -i "s/^version .*/version    1.2.3/" "$good"
    lbq repair_lamboot_entries
    [ -f "${ESP}/${BLS_DIR}/fedora-${NEW}.conf" ]
}

@test "repair leaves every entry LamBoot didn't write" {
    preset uki
    make_uki "${ESP}/EFI/Linux/arch-linux.efi" "$NEW"
    printf 'title Arch Linux\nlinux /vmlinuz-linux\noptions root=UUID=%s rw\n' "$UUID" > "${ESP}/${BLS_DIR}/arch.conf"
    printf '# Boot Loader Specification type#1 entry\ntitle      Arch Linux\nversion    %s\nmachine-id %s\nsort-key   arch\nlinux      /vmlinuz-linux\noptions    root=UUID=%s rw\n' "$NEW" "$MID" "$UUID" > "${ESP}/${BLS_DIR}/arch-${NEW}.conf"
    old_entry "mine-${NEW}" "$NEW"
    before=$(tree_sum)
    lbq repair_lamboot_entries
    lbq prune_leftover_entries
    [ "$(tree_sum)" = "$before" ]
}

@test "repair leaves an entry edited since the manifest recorded it" {
    preset uki
    make_uki "${ESP}/EFI/Linux/arch-linux.efi" "$NEW"
    old_entry "arch-${NEW}" "$NEW"
    printf 'sha256:0000  loader/entries/arch-%s.conf\n' "$NEW" > "${ESP}/${MANIFEST_PATH}"
    preset image
    : > "${ESP}/initramfs-linux.img"
    before=$(tree_sum)
    lbq repair_lamboot_entries
    [ "$(tree_sum)" = "$before" ]
}

@test "dry run writes nothing" {
    preset uki
    make_uki "${ESP}/EFI/Linux/arch-linux.efi" "$NEW"
    old_entry "arch-${NEW}" "$NEW"
    old_entry "arch-${OLD}" "$OLD"
    OPT_DRY_RUN=1
    before=$(tree_sum)
    lbq repair_lamboot_entries
    lbq prune_leftover_entries
    [ "$(tree_sum)" = "$before" ]
}

@test "an older title for vmlinuz-linux goes once the current entry exists" {
    preset image
    : > "${ESP}/initramfs-linux.img"
    old_entry "arch-${OLD}" "$OLD" /initramfs-linux.img
    old_entry arch-linux linux /initramfs-linux.img
    lbq prune_leftover_entries
    [ "$(entries | wc -l)" = 2 ]
    old_entry "arch-${NEW}" "$NEW" /initramfs-linux.img
    lbq prune_leftover_entries
    [ "$(entries)" = "arch-${NEW}.conf" ]
}

@test "an entry for a removed kernel goes, with a copy kept" {
    printf 'title      Arch Linux (%s)\nversion    %s\nmachine-id %s\nsort-key   arch\nlinux      /vmlinuz-linux-lts\noptions    root=UUID=%s rw\n' \
        "$OLD" "$OLD" "$MID" "$UUID" > "${ESP}/${BLS_DIR}/arch-${OLD}.conf"
    lbq prune_leftover_entries
    [ -z "$(entries)" ]
    [ -f "${ESP}/${EFI_DIR}/entry-backup/arch-${OLD}.conf.bak" ]
}

hook_entry() {
    DISTRO_ID=ubuntu
    printf 'kernel\n' > "${ESP}/vmlinuz-7.0"
    : > "${ESP}/initrd.img-7.0"
    printf '# Written by lamboot-kernel-hook\ntitle      Ubuntu (7.0)\nversion    7.0\nmachine-id %s\nsort-key   ubuntu\nlinux      /vmlinuz-7.0\ninitrd     /initrd.img-7.0\noptions    %s\n' \
        "${2:-$MID}" "$1" > "${ESP}/${BLS_DIR}/ubuntu-7.0.conf"
}

@test "repair restores the command line the 0.17 hook lost" {
    hook_entry "root=UUID=${UUID} rw rootflags=subvolid=5"
    echo "root=UUID=${UUID} rw rootflags=subvol=@ quiet video=efifb:off" > "$KERNEL_CMDLINE_PATH"
    lbq repair_lamboot_entries
    grep -qx "options    root=UUID=${UUID} rw rootflags=subvol=@ quiet video=efifb:off" "${ESP}/${BLS_DIR}/ubuntu-7.0.conf"
    before=$(tree_sum)
    lbq repair_lamboot_entries
    [ "$(tree_sum)" = "$before" ]
}

@test "repair takes the running command line on a host, but not a recovery boot's" {
    hook_entry "root=UUID=${UUID} rw"
    OPT_ROOT=""
    in_foreign_root() { return 1; }
    target_machine_id() { echo "$MID"; }
    # No other source; this machine's own configuration isn't the test's.
    recover_cmdline() { return 1; }
    PROC_CMDLINE_PATH="${BATS_TEST_TMPDIR}/proc"
    echo "BOOT_IMAGE=/vmlinuz-7.0 root=UUID=${UUID} ro single nomodeset" > "$PROC_CMDLINE_PATH"
    before=$(tree_sum)
    lbq repair_lamboot_entries
    [ "$(tree_sum)" = "$before" ]
    echo "BOOT_IMAGE=/vmlinuz-7.0 root=UUID=${UUID} ro quiet splash" > "$PROC_CMDLINE_PATH"
    lbq repair_lamboot_entries
    grep -qx "options    root=UUID=${UUID} ro quiet splash" "${ESP}/${BLS_DIR}/ubuntu-7.0.conf"
}

@test "a command line with anything of its own, another machine's, or another root is left" {
    echo "root=UUID=${UUID} rw quiet" > "$KERNEL_CMDLINE_PATH"
    hook_entry "root=UUID=${UUID} rw nomodeset"
    before=$(tree_sum); lbq repair_lamboot_entries; [ "$(tree_sum)" = "$before" ]
    hook_entry "root=UUID=${UUID} rw" 0000000000000000000000000000000f
    before=$(tree_sum); lbq repair_lamboot_entries; [ "$(tree_sum)" = "$before" ]
    hook_entry "root=UUID=ffff rw"
    before=$(tree_sum); lbq repair_lamboot_entries; [ "$(tree_sum)" = "$before" ]
}

# ---- What the 0.17.1 installer wrote, and booting from it -------------------

FULL="ro quiet splash video=1024x768"

# Unmarked, as the 0.17.1 installer's gap-fill wrote it: $1 version, $2 options.
gap_entry() {
    DISTRO_ID=ubuntu ENTRY_TOKEN=ubuntu
    printf 'kernel\n' > "${ESP}/vmlinuz-$1"
    : > "${ESP}/initrd.img-$1"
    printf 'title      Ubuntu (%s)\nversion    %s\nmachine-id %s\nsort-key   ubuntu\nlinux      /vmlinuz-%s\ninitrd     /initrd.img-%s\noptions    %s\n' \
        "$1" "$1" "$MID" "$1" "$1" "${2:-root=UUID=${UUID} rw}" > "${ESP}/${BLS_DIR}/ubuntu-$1.conf"
}

opts() { grep '^options' "${ESP}/${BLS_DIR}/ubuntu-$1.conf"; }
# Not bats' run: The installer has a function of that name.
repair_logged() { output=$(repair_lamboot_entries 2>&1) || true; }

# Booted from the short line, with no /etc/kernel/cmdline. The sources are those
# under the test's --root, seen as from a chroot.
booted_short_under_root() {
    PROC_CMDLINE_PATH="${BATS_TEST_TMPDIR}/proc"
    in_foreign_root() { return 0; }
    mkdir -p "${ROOT}/boot/grub" "${ROOT}/etc/default"
}

# The same on a running host, where the journal counts.
booted_short() {
    PROC_CMDLINE_PATH="${BATS_TEST_TMPDIR}/proc"
    echo "root=UUID=${UUID} rw" > "$PROC_CMDLINE_PATH"
    OPT_ROOT=""
    in_foreign_root() { return 1; }
    target_machine_id() { echo "$MID"; }
    mock_stdout_var journalctl MOCK_JOURNAL
    export MOCK_JOURNAL=""
    # This machine's own GRUB configuration isn't the test's.
    grub_cfg_cmdlines() { :; }
    grub_default_cmdline() { :; }
}

grub_cfg() {
    local u="$UUID"
    printf '%s\n' \
        "menuentry 'Ubuntu (recovery mode)' {" "linux /boot/vmlinuz-7.0 root=UUID=$u ro nomodeset" "}" \
        "menuentry 'Other' {" "linux /boot/vmlinuz-9 root=UUID=ffff ro quiet other" "}" \
        "menuentry 'Ubuntu' {" "linux /boot/vmlinuz-7.0 root=UUID=$u $1 \$vt_handoff" "}" \
        > "${ROOT}/boot/grub/grub.cfg"
}

@test "repair restores the command line of the entries the 0.17.1 installer wrote" {
    gap_entry 7.0
    echo "root=UUID=${UUID} ${FULL}" > "$KERNEL_CMDLINE_PATH"
    lbq repair_lamboot_entries
    [ "$(opts 7.0)" = "options    root=UUID=${UUID} ${FULL}" ]
    grep -qx "options    root=UUID=${UUID} rw" "${ESP}/${EFI_DIR}/entry-backup/ubuntu-7.0.conf.bak"
    before=$(tree_sum)
    lbq repair_lamboot_entries
    [ "$(tree_sum)" = "$before" ]
}

@test "an unmarked entry that was edited, or has a word of its own, is left" {
    echo "root=UUID=${UUID} ${FULL}" > "$KERNEL_CMDLINE_PATH"
    gap_entry 7.0 "root=UUID=${UUID} rw nomodeset"
    before=$(tree_sum); lbq repair_lamboot_entries; [ "$(tree_sum)" = "$before" ]
    gap_entry 7.0
    printf 'sha256:0000  loader/entries/ubuntu-7.0.conf\n' > "${ESP}/${MANIFEST_PATH}"
    before=$(tree_sum); lbq repair_lamboot_entries; [ "$(tree_sum)" = "$before" ]
}

@test "dry run of the command line repair writes nothing" {
    gap_entry 7.0
    echo "root=UUID=${UUID} ${FULL}" > "$KERNEL_CMDLINE_PATH"
    OPT_DRY_RUN=1
    before=$(tree_sum)
    lbq repair_lamboot_entries
    [ "$(tree_sum)" = "$before" ]
}

@test "booted from the short line, repair takes another entry's full one and names it" {
    booted_short
    gap_entry 7.0
    gap_entry 7.1 "root=UUID=${UUID} ${FULL}"
    gap_entry 7.2 "root=UUID=${UUID} ro single"
    repair_logged
    [[ "$output" == *"from the entry ubuntu-7.1.conf"* ]]
    [ "$(opts 7.0)" = "options    root=UUID=${UUID} ${FULL}" ]
    [ "$(opts 7.2)" = "options    root=UUID=${UUID} ro single" ]
}

@test "booted from the short line, repair takes grub.cfg's ordinary entry for this root" {
    booted_short_under_root
    grub_cfg "ro quiet splash"
    gap_entry 7.0
    repair_logged
    [[ "$output" == *"from /boot/grub/grub.cfg"* ]]
    [ "$(opts 7.0)" = "options    root=UUID=${UUID} ro quiet splash" ]
}

@test "without a grub.cfg line, repair composes it from /etc/default/grub" {
    booted_short_under_root
    : > "${ROOT}/boot/grub/grub.cfg"
    printf 'GRUB_CMDLINE_LINUX="console=ttyS0"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet"\n' > "${ROOT}/etc/default/grub"
    gap_entry 7.0
    repair_logged
    [[ "$output" == *"from /etc/default/grub"* ]]
    [ "$(opts 7.0)" = "options    root=UUID=${UUID} ro console=ttyS0 quiet" ]
}

@test "booted from the short line, repair takes an earlier boot's from the journal" {
    booted_short
    export MOCK_JOURNAL="Command line: BOOT_IMAGE=/vmlinuz-7.0 root=UUID=${UUID} ro quiet splash"
    gap_entry 7.0
    repair_logged
    [[ "$output" == *"from the journal of an earlier boot"* ]]
    [ "$(opts 7.0)" = "options    root=UUID=${UUID} ro quiet splash" ]
}

@test "another root's or a rescue line is no source, and repair says what to do" {
    booted_short
    export MOCK_JOURNAL="Command line: root=UUID=ffff ro quiet"
    gap_entry 7.0
    before=$(tree_sum)
    repair_logged
    [[ "$output" == *"ubuntu-7.0.conf has only"*"/etc/kernel/cmdline"* ]]
    [ "$(tree_sum)" = "$before" ]
    export MOCK_JOURNAL="Command line: root=UUID=${UUID} ro emergency"
    lbq repair_lamboot_entries
    [ "$(tree_sum)" = "$before" ]
}

# ---- 33e -------------------------------------------------------------------

shim_env() {
    SECURE_BOOT=1 OPT_SET_DEFAULT=1 OPT_SET_DEFAULT_EXPLICIT=0 OPT_NO_SHIM=0 OPT_NO_EFI_ENTRY=0 IS_CHROOT=0
    OPT_ROOT=""
    EFI_SUFFIX=x64
    : > "${ESP}/${EFI_DIR}/shimx64.efi"
    LAMBOOT_EFIVARS_DIR="${BATS_TEST_TMPDIR}/efivars"
    mkdir -p "$LAMBOOT_EFIVARS_DIR"
    find_lamboot_entry() { echo 0003; }
    shim_db_trust() { return 2; }
    mock_stdout_var efibootmgr MOCK_EFI
    mock_stdout_var mokutil MOCK_MOK
    export MOCK_EFI="BootOrder: 0001,0003" MOCK_MOK=""
}

@test "a shim entry isn't made the default before the certificate is trusted" {
    shim_env
    lbq hold_default_for_untrusted_shim_entry
    [ "$OPT_SET_DEFAULT" = 0 ]
}

@test "a shim entry is made the default once MOK lists the certificate" {
    shim_env
    export MOCK_MOK="Subject: CN=LamBoot Release Signing"
    lbq hold_default_for_untrusted_shim_entry
    [ "$OPT_SET_DEFAULT" = 1 ]
}

@test "a shim entry that is already first, or asked for, stays the default" {
    shim_env
    export MOCK_EFI="BootOrder: 0003,0001"
    lbq hold_default_for_untrusted_shim_entry
    [ "$OPT_SET_DEFAULT" = 1 ]
    export MOCK_EFI="BootOrder: 0001,0003"
    OPT_SET_DEFAULT_EXPLICIT=1
    lbq hold_default_for_untrusted_shim_entry
    [ "$OPT_SET_DEFAULT" = 1 ]
}

# ---- 31g -------------------------------------------------------------------

@test "--allow-bios-boot sets only the BIOS override" {
    lbq parse_options --allow-bios-boot
    [ "$OPT_ALLOW_BIOS" = 1 ]
    [ "$OPT_FORCE" = 0 ]
}

@test "verification looks at the file a uki entry names" {
    OPT_QUIET=0
    mkdir -p "${ESP}/${ENTRY_TOKEN}"
    printf 'title Image\nuki /%s/a.efi\n' "$ENTRY_TOKEN" > "${ESP}/${BLS_DIR}/image.conf"
    output=$(verify_bls_entry "${ESP}/${BLS_DIR}/image.conf") && status=0 || status=$?
    [ "$status" -ne 0 ]
    [[ "$output" == *"UKI MISSING"* ]]
    printf 'uki\n' > "${ESP}/${ENTRY_TOKEN}/a.efi"
    output=$(verify_bls_entry "${ESP}/${BLS_DIR}/image.conf") && status=0 || status=$?
    [ "$status" -eq 0 ]
    [[ "$output" == *" UKI"* && "$output" != *MISSING* ]]
}

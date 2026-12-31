#!/usr/bin/env bats
#
# Dual contract for the mkinitcpio hooks lamboot-install sets in a target root.
#
# flexibility: a root on LUKS or LVM gets the hooks that open it, and the
#   initramfs is built again when the line changed.
# security: the hook always belongs to the options the entries carry. `encrypt`
#   reads cryptdevice= and sd-encrypt reads rd.luks.*, and neither reads the
#   other's, so a wrong pair is a system that never unlocks its disk.

load helper

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_DRY_RUN=0
    ROOT="${BATS_TEST_TMPDIR}/root"
    OPT_ROOT="$ROOT"
    CONF="${ROOT}/etc/mkinitcpio.conf"
    CHROOT_LOG="${BATS_TEST_TMPDIR}/chroot.log"
    export CHROOT_LOG
    mkdir -p "${ROOT}/etc/kernel"
    : > "$CHROOT_LOG"
    printf '#!/usr/bin/env bash\necho "$*" >> "$CHROOT_LOG"\n' > "${MOCK_BIN}/chroot"
    # Everything counts as mounted, so nothing is bind-mounted.
    printf '#!/usr/bin/env bash\nexit 0\n' > "${MOCK_BIN}/mountpoint"
    chmod +x "${MOCK_BIN}/chroot" "${MOCK_BIN}/mountpoint"
}

hooks() {
    printf '#    HOOKS=(base udev block encrypt lvm2 filesystems)\nHOOKS=(%s)\n' "$1" > "$CONF"
}
active_hooks() { grep '^HOOKS=(' "$CONF"; }
cmdline() { printf '%s\n' "$1" > "${ROOT}/etc/kernel/cmdline"; }

@test "sec: encrypt stays when the command line has cryptdevice=" {
    hooks "base udev autodetect microcode modconf kms keyboard keymap consolefont block encrypt filesystems fsck"
    cmdline "cryptdevice=PARTUUID=4dd384bc-10c7-4e19-8c1b-5c5703d4a8ad:root root=/dev/mapper/root rw"
    before=$(active_hooks)
    lbq ensure_mkinitcpio_hooks "$CONF" 0 1
    [ "$(active_hooks)" = "$before" ]
    [ ! -s "$CHROOT_LOG" ]
}

@test "sec: encrypt lvm2 stays for LVM on LUKS with cryptdevice= later in the line" {
    hooks "base udev autodetect block encrypt lvm2 filesystems fsck"
    cmdline "root=/dev/mapper/ArchinstallVg-root cryptdevice=UUID=1111-2222:cryptlvm rw"
    before=$(active_hooks)
    lbq ensure_mkinitcpio_hooks "$CONF" 1 1
    [ "$(active_hooks)" = "$before" ]
    [ ! -s "$CHROOT_LOG" ]
}

@test "flex: with rd.luks options encrypt becomes sd-encrypt and the initramfs is rebuilt" {
    hooks "base udev autodetect block encrypt lvm2 filesystems fsck"
    cmdline "rd.luks.uuid=1111-2222 root=/dev/mapper/ArchinstallVg-root rw"
    lbq ensure_mkinitcpio_hooks "$CONF" 1 1
    [[ "$(active_hooks)" == *" systemd "*" block sd-encrypt lvm2 "* ]]
    [[ "$(active_hooks)" != *" encrypt "* ]]
    grep -q 'mkinitcpio -P' "$CHROOT_LOG"
}

@test "flex: without a command line file encrypt becomes sd-encrypt, as the entries need" {
    hooks "base udev autodetect block encrypt filesystems fsck"
    lbq ensure_mkinitcpio_hooks "$CONF" 0 1
    [[ "$(active_hooks)" == *" block sd-encrypt filesystems "* ]]
}

@test "sec: a parameter that only ends in cryptdevice= doesn't count" {
    hooks "base udev autodetect block encrypt filesystems fsck"
    cmdline "foo.cryptdevice=1 rd.luks.uuid=1111-2222 rw"
    lbq ensure_mkinitcpio_hooks "$CONF" 0 1
    [[ "$(active_hooks)" == *" sd-encrypt "* ]]
}

@test "flex: plain LVM gets lvm2 after block, only on the active line" {
    hooks "base udev autodetect block filesystems fsck"
    lbq ensure_mkinitcpio_hooks "$CONF" 1 0
    [[ "$(active_hooks)" == *" block lvm2 filesystems "* ]]
    [ "$(grep -c '^#    HOOKS=(base udev block encrypt lvm2 filesystems)$' "$CONF")" -eq 1 ]
}

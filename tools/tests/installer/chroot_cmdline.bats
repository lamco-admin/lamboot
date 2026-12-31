#!/usr/bin/env bats
#
# Where lamboot-install takes the kernel command line for the BLS entries it
# writes. An installer that runs it inside the target's chroot without --root
# (Calamares' bootloader module does, through check_target_env_call) has the
# live system's /proc mounted there, so up to 0.17.0 a target with no
# /etc/kernel/cmdline got the live ISO's command line (archisolabel= and the
# like) in its entries. The chroot check in detect_chroot didn't catch it,
# because it only looks when /sys/firmware/efi is missing, and an installer's
# chroot has the live system's /sys bind-mounted.
#
# flexibility: a target's /etc/kernel/cmdline wins wherever it exists; a btrfs
#   root keeps its subvolume; a host install still reads /proc/cmdline.
# security: in a chroot the live system's command line never reaches the
#   target's entries.

load helper

ROOT_UUID="0b6d3c1e-1111-2222-3333-444455556666"

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_ROOT=""
    KERNEL_CMDLINE=""
    KERNEL_CMDLINE_PATH="${BATS_TEST_TMPDIR}/no-cmdline-here"
    TARGET_GRUB_DEFAULT="${BATS_TEST_TMPDIR}/grub"
    FINDMNT_LOG="${BATS_TEST_TMPDIR}/findmnt.log"
    export FINDMNT_LOG
    # The target's root as findmnt reports it from inside the chroot, where the
    # target is "/". Tests change it for other filesystems.
    MOCK_ROOT_MOUNT="/dev/vda2 ${ROOT_UUID} ext4 rw,relatime"
    export MOCK_ROOT_MOUNT
    cat > "${MOCK_BIN}/findmnt" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FINDMNT_LOG"
cols="" target=""
while [ $# -gt 0 ]; do
    case "$1" in
        -no|-o) cols="$2"; shift 2 ;;
        --target) target="$2"; shift 2 ;;
        -*) shift ;;
        *) target="$1"; shift ;;
    esac
done
[ "$target" = "/" ] || exit 1
case "$cols" in
    SOURCE,UUID,FSTYPE,OPTIONS) echo "$MOCK_ROOT_MOUNT" ;;
    SOURCE) echo "${MOCK_ROOT_MOUNT%% *}" ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "${MOCK_BIN}/findmnt"
    # No crypt layer under the root device.
    mock_stdout_var lsblk NO_LSBLK_OUTPUT
}

# ===========================================================================
# In a chroot without --root
# ===========================================================================

@test "in a chroot, a target without /etc/kernel/cmdline gets its own root, not the live command line" {
    in_foreign_root() { return 0; }
    lbq get_kernel_cmdline
    [ "$KERNEL_CMDLINE" = "root=UUID=${ROOT_UUID} rw" ]
}

@test "in a chroot, what the target's GRUB gives its kernels comes along, but no root of its own and nothing to expand" {
    in_foreign_root() { return 0; }
    printf 'GRUB_CMDLINE_LINUX="root=/dev/sdz1 resume=UUID=feed $(id)"\nGRUB_CMDLINE_LINUX_DEFAULT="quiet splash rw"\n' > "$TARGET_GRUB_DEFAULT"
    lbq get_kernel_cmdline
    [ "$KERNEL_CMDLINE" = "root=UUID=${ROOT_UUID} rw resume=UUID=feed quiet splash" ]
}

@test "in a chroot, a btrfs root keeps its subvolume" {
    in_foreign_root() { return 0; }
    MOCK_ROOT_MOUNT="/dev/vda2 ${ROOT_UUID} btrfs rw,noatime,compress=zstd:3,subvol=/@"
    lbq get_kernel_cmdline
    [ "$KERNEL_CMDLINE" = "root=UUID=${ROOT_UUID} rw rootflags=subvol=@" ]
}

@test "in a chroot, the target's /etc/kernel/cmdline is used as written" {
    in_foreign_root() { return 0; }
    KERNEL_CMDLINE_PATH="${BATS_TEST_TMPDIR}/cmdline"
    echo "quiet splash rw root=UUID=${ROOT_UUID} resume=UUID=feed" > "$KERNEL_CMDLINE_PATH"
    lbq get_kernel_cmdline
    [ "$KERNEL_CMDLINE" = "quiet splash rw root=UUID=${ROOT_UUID} resume=UUID=feed" ]
}

# ===========================================================================
# On the host
# ===========================================================================

@test "on the host, the running kernel's command line is used, not the root mount" {
    [ -r /proc/cmdline ] || skip "no /proc/cmdline here"
    in_foreign_root() { return 1; }
    lbq get_kernel_cmdline
    [ "$KERNEL_CMDLINE" != "root=UUID=${ROOT_UUID} rw" ]
    ! grep -q 'SOURCE,UUID,FSTYPE,OPTIONS' "$FINDMNT_LOG" 2>/dev/null
}

# up to 0.17.0 in_foreign_root ran stat on /proc/1/root without -L, which
# describes the procfs link and not PID 1's root, so every host was a chroot.
@test "in_foreign_root is false outside a chroot" {
    mock_stat_proc_root yes
    lbq in_foreign_root
    [ "$status" -ne 0 ]
}

@test "in_foreign_root is true in a chroot" {
    mock_stat_proc_root no
    lbq in_foreign_root
    [ "$status" -eq 0 ]
}

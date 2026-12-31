#!/usr/bin/env bats
#
# The btrfs subvolume lamboot-install puts in the BLS entries' rootflags= when
# it synthesizes the kernel command line from the target's root mount (under
# --root, in an installer's chroot, or for a /etc/kernel/cmdline that has no
# root=). Up to 0.17.0 it took the first of subvol= and subvolid= in findmnt's
# options, and the kernel prints subvolid= first, so a root on subvolume @
# got rootflags=subvolid=256 and the top-level subvolume got subvolid=5.
# findmnt's "/dev/vda3[/@]" source also reached root= and lsblk unchanged, so a
# btrfs root on LUKS never got its rd.luks options.
#
# flexibility: the subvolume is named by path on every layout the distros ship.
# security: when the root can't be named, no rootflags= is written, and a wrong
#   one is never written.

load helper

MP="/mnt/target"

setup() {
    setup_mock_path
    load_installer
    set +u
    OPT_ROOT="$MP"
    OPT_JSON=0
    KERNEL_CMDLINE=""
    PARTIAL_FAILURE=0
    export MOCK_FS_UUID="0b6d3c1e-1111-2222-3333-444455556666"
    BTRFS_MP="$MP"
    mock_findmnt_mountinfo
    mock_stdout_var lsblk NO_LSBLK_OUTPUT
}

cmdline_after_synthesis() {
    synthesize_cmdline_from_mount 2>"${BATS_TEST_TMPDIR}/err"
    printf '%s' "$KERNEL_CMDLINE"
}

@test "an @ root gets the subvolume's path, not its id" {
    btrfs_root_shape at-subvolume
    synthesize_cmdline_from_mount
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvol=@" ]
}

@test "Fedora's root subvolume is named by path" {
    btrfs_root_shape fedora-root
    synthesize_cmdline_from_mount
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvol=root" ]
}

@test "an openSUSE snapshot root names the snapshot's subvolume" {
    btrfs_root_shape opensuse-snapshot
    synthesize_cmdline_from_mount
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvol=@/.snapshots/1/snapshot" ]
}

@test "a root that is the top-level subvolume gets no rootflags" {
    btrfs_root_shape top-level
    synthesize_cmdline_from_mount
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} rw" ]
}

@test "a top-level root gets subvolid=5 only when the default subvolume is another one" {
    btrfs_root_shape top-level-not-default
    synthesize_cmdline_from_mount
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvolid=5" ]
}

@test "a bound subvolume directory is named by the subvolume it is" {
    btrfs_root_shape bind-of-subvolume
    synthesize_cmdline_from_mount
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvol=@" ]
}

@test "a bind mount of a directory inside a subvolume gets no rootflags and a warning" {
    btrfs_root_shape bind-of-directory
    synthesize_cmdline_from_mount 2>"${BATS_TEST_TMPDIR}/err"
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} rw" ]
    grep -q "bind mount of /@/var/lib/machines/root inside btrfs subvolume /@" "${BATS_TEST_TMPDIR}/err"
}

@test "a subvolume path that can't be written on a command line gets no rootflags and a warning" {
    btrfs_root_shape spaced-path
    synthesize_cmdline_from_mount 2>"${BATS_TEST_TMPDIR}/err"
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} rw" ]
    grep -q "can't be written on a command line" "${BATS_TEST_TMPDIR}/err"
}

@test "a btrfs root on LUKS is seen through findmnt's bracketed source" {
    btrfs_root_shape luks
    cat > "${MOCK_BIN}/lsblk" <<'EOF2'
#!/usr/bin/env bash
[ "${!#}" = "/dev/mapper/cryptroot" ] || exit 32
printf 'cryptroot crypt\nvda3 part\nvda disk\n'
EOF2
    chmod +x "${MOCK_BIN}/lsblk"
    mock_stdout_var cryptsetup MOCK_LUKS_UUID
    export MOCK_LUKS_UUID="9c1f2e3d-aaaa-bbbb-cccc-ddddeeeeffff"
    synthesize_cmdline_from_mount
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvol=@ rd.luks.uuid=${MOCK_LUKS_UUID} rd.luks.name=${MOCK_LUKS_UUID}=cryptroot" ]
}

@test "a cmdline file without root= gets the device and the subvolume of the root" {
    btrfs_root_shape at-subvolume
    KERNEL_CMDLINE="quiet loglevel=3"
    ensure_root_in_kernel_cmdline
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} ro rootflags=subvol=@ quiet loglevel=3" ]
}

@test "a cmdline file with its own rootflags= keeps it" {
    btrfs_root_shape at-subvolume
    KERNEL_CMDLINE="quiet rootflags=compress=zstd"
    ensure_root_in_kernel_cmdline
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} ro quiet rootflags=compress=zstd" ]
}

@test "a cmdline file without root= on a top-level root gets no rootflags" {
    btrfs_root_shape top-level
    KERNEL_CMDLINE="quiet"
    ensure_root_in_kernel_cmdline
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} ro quiet" ]
}

@test "an empty cmdline gets just the root" {
    btrfs_root_shape at-subvolume
    KERNEL_CMDLINE=""
    ensure_root_in_kernel_cmdline
    [ "$KERNEL_CMDLINE" = "root=UUID=${MOCK_FS_UUID} ro rootflags=subvol=@" ]
}

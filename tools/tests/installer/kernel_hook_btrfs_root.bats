#!/usr/bin/env bats
#
# The btrfs subvolume lamboot-kernel-hook puts in an entry's rootflags=. On a
# btrfs-root host with no /etc/kernel/cmdline the hook wrote rootflags=subvolid=5
# (or a subvolid=N that differed from what systemd and the kernel were given),
# which no layout needed. Three faults met in it:
#   * in_foreign_root ran stat on /proc/1/root without -L, which describes the
#     procfs link, so every host looked like a chroot and the mount-derived
#     command line replaced /proc/cmdline;
#   * it took whichever of subvol= and subvolid= came first, and the kernel
#     prints subvolid= first;
#   * findmnt's "/dev/vda3[/@]" source went to root= and to lsblk unchanged.
#
# flexibility: the root's subvolume is named by path on every layout the
#   distros ship (@, Fedora's root, openSUSE's snapshots, a bound subvolume),
#   with and without LUKS.
# security: when the root can't be named, no rootflags= is written, and a
#   wrong one is never written.

load helper

HOOK="${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"
export MOCK_FS_UUID="0b6d3c1e-1111-2222-3333-444455556666"

setup() {
    setup_mock_path
    # shellcheck disable=SC1090
    source "$HOOK"
    set +u +o pipefail
    CMDLINE_FILE="${BATS_TEST_TMPDIR}/no-cmdline-here"
    in_foreign_root() { return 0; }
    mock_findmnt_mountinfo
    mock_stdout_var lsblk NO_LSBLK_OUTPUT
}

# What the hook writes for the root of SHAPE: the whole options line.
options_for() {
    btrfs_root_shape "$1"
    get_kernel_cmdline
}

@test "an @ root gets the subvolume's path, not its id" {
    btrfs_root_shape at-subvolume
    lb get_kernel_cmdline
    [ "$output" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvol=@" ]
}

@test "Fedora's root subvolume is named by path" {
    btrfs_root_shape fedora-root
    lb get_kernel_cmdline
    [ "$output" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvol=root" ]
}

@test "an openSUSE snapshot root names the snapshot's subvolume" {
    btrfs_root_shape opensuse-snapshot
    lb get_kernel_cmdline
    [ "$output" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvol=@/.snapshots/1/snapshot" ]
}

@test "a root that is the top-level subvolume gets no rootflags" {
    btrfs_root_shape top-level
    lb get_kernel_cmdline
    [ "$output" = "root=UUID=${MOCK_FS_UUID} rw" ]
}

@test "a top-level root gets subvolid=5 only when the default subvolume is another one" {
    btrfs_root_shape top-level-not-default
    lb get_kernel_cmdline
    [ "$output" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvolid=5" ]
}

@test "a bound subvolume directory is named by the subvolume it is" {
    btrfs_root_shape bind-of-subvolume
    lb get_kernel_cmdline
    [ "$output" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvol=@" ]
}

@test "a bind mount of a directory inside a subvolume gets no rootflags and a warning" {
    btrfs_root_shape bind-of-directory
    get_kernel_cmdline >"${BATS_TEST_TMPDIR}/out" 2>"${BATS_TEST_TMPDIR}/err"
    [ "$(cat "${BATS_TEST_TMPDIR}/out")" = "root=UUID=${MOCK_FS_UUID} rw" ]
    grep -q "bind mount of /@/var/lib/machines/root inside btrfs subvolume /@" "${BATS_TEST_TMPDIR}/err"
}

@test "a subvolume path that can't be written on a command line gets no rootflags and a warning" {
    btrfs_root_shape spaced-path
    get_kernel_cmdline >"${BATS_TEST_TMPDIR}/out" 2>"${BATS_TEST_TMPDIR}/err"
    [ "$(cat "${BATS_TEST_TMPDIR}/out")" = "root=UUID=${MOCK_FS_UUID} rw" ]
    grep -q "can't be written on a command line" "${BATS_TEST_TMPDIR}/err"
}

@test "options with neither subvol= nor subvolid= get no rootflags and a warning" {
    lb btrfs_rootflags / "rw,relatime"
    [ -z "$output" ]
    btrfs_rootflags / "rw,relatime" 2>&1 >/dev/null | grep -q "can't tell which btrfs subvolume"
}

@test "a btrfs root on LUKS is seen through findmnt's bracketed source" {
    btrfs_root_shape luks
    # lsblk only knows the real node name, as the real one does.
    cat > "${MOCK_BIN}/lsblk" <<'EOF2'
#!/usr/bin/env bash
[ "${!#}" = "/dev/mapper/cryptroot" ] || exit 32
printf 'cryptroot crypt\nvda3 part\nvda disk\n'
EOF2
    chmod +x "${MOCK_BIN}/lsblk"
    mock_stdout_var cryptsetup MOCK_LUKS_UUID
    export MOCK_LUKS_UUID="9c1f2e3d-aaaa-bbbb-cccc-ddddeeeeffff"
    lb get_kernel_cmdline
    [ "$output" = "root=UUID=${MOCK_FS_UUID} rw rootflags=subvol=@ rd.luks.uuid=${MOCK_LUKS_UUID} rd.luks.name=${MOCK_LUKS_UUID}=cryptroot" ]
}

# ===========================================================================
# /etc/kernel/cmdline without root=
# ===========================================================================

@test "a cmdline file without root= gets the device and the subvolume of the root" {
    btrfs_root_shape at-subvolume
    lb ensure_root_in_cmdline "quiet loglevel=3"
    [ "$output" = "root=UUID=${MOCK_FS_UUID} ro rootflags=subvol=@ quiet loglevel=3" ]
}

@test "a cmdline file with its own rootflags= keeps it" {
    btrfs_root_shape at-subvolume
    lb ensure_root_in_cmdline "quiet rootflags=compress=zstd"
    [ "$output" = "root=UUID=${MOCK_FS_UUID} ro quiet rootflags=compress=zstd" ]
}

@test "a cmdline file without root= on a top-level root gets no rootflags" {
    btrfs_root_shape top-level
    lb ensure_root_in_cmdline "quiet"
    [ "$output" = "root=UUID=${MOCK_FS_UUID} ro quiet" ]
}

@test "a cmdline that has root= is left as written" {
    btrfs_root_shape at-subvolume
    lb ensure_root_in_cmdline "root=UUID=feed rw"
    [ "$output" = "root=UUID=feed rw" ]
}

# ===========================================================================
# in_foreign_root
# ===========================================================================

@test "in_foreign_root is false on a host, where PID 1's root is this root" {
    unset -f in_foreign_root
    source "$HOOK"
    mock_stat_proc_root yes
    lbq in_foreign_root
    [ "$status" -ne 0 ]
}

@test "in_foreign_root is true in a chroot, where PID 1's root is another directory" {
    unset -f in_foreign_root
    source "$HOOK"
    mock_stat_proc_root no
    lbq in_foreign_root
    [ "$status" -eq 0 ]
}

#!/usr/bin/env bats
#
# The kernel command line lamboot-kernel-hook writes into a new kernel's BLS
# entry. The hook runs whenever a kernel is installed, which can be inside an
# installer's chroot of the target, where /proc is the live system's. Up to
# 0.17.0 a target with no /etc/kernel/cmdline then got the live ISO's command
# line in the entry.
#
# flexibility: /etc/kernel/cmdline wins wherever it exists; in a chroot the
#   entry gets what the target's root needs, its subvolume on btrfs and its
#   LUKS volume included; a host still uses its running kernel's command line.
# security: in a chroot the live system's command line never reaches the
#   target's entry.

load helper

HOOK="${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"
ROOT_UUID="0b6d3c1e-1111-2222-3333-444455556666"
LUKS_UUID="9c1f2e3d-aaaa-bbbb-cccc-ddddeeeeffff"

setup() {
    setup_mock_path
    # shellcheck disable=SC1090
    source "$HOOK"
    set +u +o pipefail
    CMDLINE_FILE="${BATS_TEST_TMPDIR}/no-cmdline-here"
    # The target's root as findmnt reports it from inside the chroot, where the
    # target is "/".
    MOCK_ROOT_MOUNT="/dev/vda2 ${ROOT_UUID} ext4 rw,relatime"
    export MOCK_ROOT_MOUNT
    cat > "${MOCK_BIN}/findmnt" <<'EOF'
#!/usr/bin/env bash
cols="" target=""
while [ $# -gt 0 ]; do
    case "$1" in
        -no|-o) cols="$2"; shift 2 ;;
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
    # No crypt layer under the root unless a test sets one.
    mock_stdout_var lsblk MOCK_LSBLK
    mock_stdout_var cryptsetup MOCK_LUKS_UUID
}

@test "in a chroot without /etc/kernel/cmdline, the entry gets the target's root by UUID" {
    in_foreign_root() { return 0; }
    lb get_kernel_cmdline
    [ "$output" = "root=UUID=${ROOT_UUID} rw" ]
}

@test "in a chroot, a btrfs root keeps the subvolume it's mounted from, by path" {
    in_foreign_root() { return 0; }
    MOCK_ROOT_MOUNT="/dev/vda2 ${ROOT_UUID} btrfs rw,noatime,compress=zstd:3,ssd,space_cache=v2,subvolid=256,subvol=/@"
    lb get_kernel_cmdline
    [ "$output" = "root=UUID=${ROOT_UUID} rw rootflags=subvol=@" ]
}

@test "in a chroot, a root on LUKS names its volume" {
    in_foreign_root() { return 0; }
    MOCK_ROOT_MOUNT="/dev/mapper/cryptroot ${ROOT_UUID} ext4 rw,relatime"
    MOCK_LSBLK=$'cryptroot crypt\nvda2 part\nvda disk'
    MOCK_LUKS_UUID="$LUKS_UUID"
    export MOCK_LSBLK MOCK_LUKS_UUID
    lb get_kernel_cmdline
    [ "$output" = "root=UUID=${ROOT_UUID} rw rd.luks.uuid=${LUKS_UUID} rd.luks.name=${LUKS_UUID}=cryptroot" ]
}

@test "in a chroot, the entry's options carry the target's root and need nothing added" {
    in_foreign_root() { return 0; }
    lb get_kernel_cmdline
    lb ensure_root_in_cmdline "$output"
    [ "$output" = "root=UUID=${ROOT_UUID} rw" ]
}

@test "in a chroot, /etc/kernel/cmdline is used as written" {
    in_foreign_root() { return 0; }
    CMDLINE_FILE="${BATS_TEST_TMPDIR}/cmdline"
    echo "quiet rw root=UUID=${ROOT_UUID}" > "$CMDLINE_FILE"
    lb get_kernel_cmdline
    [ "$output" = "quiet rw root=UUID=${ROOT_UUID}" ]
}

@test "on the host, the running kernel's command line is used, not the root mount" {
    [ -s /proc/cmdline ] || skip "no /proc/cmdline here"
    in_foreign_root() { return 1; }
    lb get_kernel_cmdline
    [ -n "$output" ]
    [ "$output" != "root=UUID=${ROOT_UUID} rw" ]
}

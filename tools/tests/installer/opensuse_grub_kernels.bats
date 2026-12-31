#!/usr/bin/env bats
#
# openSUSE with LOADER_TYPE=grub2-efi: A kernel install or removal runs
# grub2-mkconfig and nothing else, so LamBoot follows from /etc/grub.d. The
# entries are in the root's own /boot, which `snapper rollback` takes back.
#
# flexibility: a new kernel gets an entry, a removed one loses it, an older
#   installation's ESP entries move over, and each system is told the truth.
# security: nothing of anyone else's is removed, grub2-mkconfig never fails or
#   gets text from the hook, and coverage isn't claimed without an event.

load helper

HOOK="${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"
OLD=6.12.0-160000.41-default
NEW=6.12.0-160000.42-default
MID=032f2a6a88c44586818482b579dd4f01

setup() {
    setup_mock_path
    mock_findmnt_mountinfo
    T="$BATS_TEST_TMPDIR"
    R="${T}/root"
    E="${T}/esp"
    mkdir -p "${R}/boot" "${R}/etc/sysconfig" "${R}/etc/grub.d" "${E}/EFI/LamBoot" "${E}/loader/entries"
    echo "$MID" > "${R}/etc/machine-id"
    printf 'ID="opensuse-leap"\nPRETTY_NAME="openSUSE Leap 16.0"\n' > "${R}/etc/os-release"
    echo 'LOADER_TYPE="grub2-efi"' > "${R}/etc/sysconfig/bootloader"
    BTRFS_MP="$R" btrfs_root_shape opensuse-snapshot
}

kernel() {
    mkdir -p "${R}/usr/lib/modules/$1/kernel"
    : > "${R}/boot/vmlinuz-$1"
    : > "${R}/boot/initrd-$1"
}

# entry DIR VERSION [OPTIONS] [MARK]
entry() {
    mkdir -p "$1"
    printf '%s\ntitle      openSUSE Leap 16.0 (%s)\nversion    %s\nmachine-id %s\nsort-key   opensuse-leap\nlinux      /boot/vmlinuz-%s\ninitrd     /boot/initrd-%s\noptions    %s\n' \
        "${4:-# Written by lamboot-install}" "$2" "$2" "$MID" "$2" "$2" "${3:-root=UUID=aa mitigations=auto}" \
        > "$1/opensuse-leap-$2.conf"
}

load_hook() {
    # shellcheck disable=SC1090
    source "$HOOK"
    set +u +o pipefail
    SYSROOT="$R"
    CMDLINE_FILE="${R}/etc/kernel/cmdline"
    export LAMBOOT_PCRLOCK_TOOL=/bin/true
    in_foreign_root() { return 1; }
    find_esp() { ESP="$E"; BLS_DIR="${E}/loader/entries"; }
}

@test "sync: the new kernel gets an entry with the last one's command line, the removed one loses its own" {
    load_hook
    kernel "$NEW"
    entry "${R}/boot/loader/entries" "$OLD" "root=UUID=aa quiet custom=1"
    lb do_sync
    [ "$status" -eq 0 ]
    [ ! -e "${R}/boot/loader/entries/opensuse-leap-${OLD}.conf" ]
    local new="${R}/boot/loader/entries/opensuse-leap-${NEW}.conf"
    grep -qx "linux      /boot/vmlinuz-${NEW}" "$new"
    grep -qx "initrd     /boot/initrd-${NEW}" "$new"
    grep -qx 'options    root=UUID=aa quiet custom=1' "$new"
    [ -z "$(ls "${E}/loader/entries")" ]
}

@test "sync: the ESP needn't be mounted when the entries follow the root" {
    load_hook
    find_esp() { return 1; }
    kernel "$NEW"
    lb do_sync
    [ "$status" -eq 0 ]
    [ -f "${R}/boot/loader/entries/opensuse-leap-${NEW}.conf" ]
}

@test "sync: after LamBoot was removed, nothing is written or taken away" {
    load_hook
    rmdir "${E}/EFI/LamBoot"
    kernel "$NEW"
    entry "${R}/boot/loader/entries" "$OLD"
    lb do_sync
    [ "$status" -eq 0 ]
    [ "$(ls "${R}/boot/loader/entries")" = "opensuse-leap-${OLD}.conf" ]
}

@test "sync: entries that aren't LamBoot's or are another system's stay, and so does a /boot with no kernel" {
    load_hook
    entry "${E}/loader/entries" "$OLD" x "# Written by someone"
    entry "${R}/boot/loader/entries" "$OLD"
    lb do_sync
    [ -f "${R}/boot/loader/entries/opensuse-leap-${OLD}.conf" ]
    kernel "$NEW"
    entry "${E}/loader/entries" 6.0.0-1-default
    sed -i "s/${MID}/ffffffffffffffffffffffffffffffff/" "${E}/loader/entries/opensuse-leap-6.0.0-1-default.conf"
    lb do_sync
    [ -f "${E}/loader/entries/opensuse-leap-${OLD}.conf" ]
    [ -f "${E}/loader/entries/opensuse-leap-6.0.0-1-default.conf" ]
}

@test "sync: a snapshot's rootflags never get into an entry that follows the root" {
    load_hook
    kernel "$NEW"
    entry "${R}/boot/loader/entries" "$OLD" "root=UUID=aa rootflags=subvol=@/.snapshots/4/snapshot quiet"
    lb do_sync
    grep -qx 'options    root=UUID=aa quiet' "${R}/boot/loader/entries/opensuse-leap-${NEW}.conf"
}

@test "entries stay on the ESP with another loader, filesystem, layout or a separate /boot" {
    load_hook
    entries_follow_root "$R"
    echo 'LOADER_TYPE="grub2-bls"' > "${R}/etc/sysconfig/bootloader"
    ! entries_follow_root "$R"
    echo 'LOADER_TYPE="grub2-efi"' > "${R}/etc/sysconfig/bootloader"
    BTRFS_MP="$R" btrfs_root_shape at-subvolume
    ! entries_follow_root "$R"
    export MOCK_MOUNTINFO="37 1 8:3 / ${R} rw - ext4 /dev/vda3 rw"
    ! entries_follow_root "$R"
    BTRFS_MP="$R" btrfs_root_shape opensuse-snapshot
    MOCK_MOUNTINFO+=$'\n'"41 37 8:2 / ${R}/boot rw - ext4 /dev/vda2 rw"
    ! entries_follow_root "$R"
}

installer() {
    load_installer
    set +u
    OPT_ROOT="$R" ESP="$E" OPT_JSON=0 OPT_DRY_RUN=0 OPT_NO_BLS=0 NATIVE_ENTRY_MANAGER=none
    DISTRO_ID=opensuse-leap ENTRY_TOKEN=opensuse-leap KERNEL_INSTALL_DIR="${R}/usr/lib/kernel/install.d"
    MANIFEST_ENTRIES=() EXISTING_BLS=() COVERED_VERSIONS=()
}

@test "installer: entries go to the root's /boot, and an older installation's ESP entry moves there" {
    installer
    kernel "$NEW"
    entry "${E}/loader/entries" "$NEW" "root=UUID=aa edited=1"
    lbq detect_bls_target
    [ "$BLS_PLACEMENT" = root_snapshot ]
    [ "$BLS_INSTALL_DIR" = "${R}/boot/loader/entries" ]
    mkdir -p "$BLS_INSTALL_DIR"
    lbq move_entries_to_root
    [ ! -e "${E}/loader/entries/opensuse-leap-${NEW}.conf" ]
    grep -q 'edited=1' "${BLS_INSTALL_DIR}/opensuse-leap-${NEW}.conf"
    [[ "${MANIFEST_ENTRIES[*]}" == *"boot:loader/entries/opensuse-leap-${NEW}.conf"* ]]
}

@test "installer: the grub.d script is written only for grub2-efi, and removed again" {
    installer
    lbq install_grub_kernel_hook
    [ -x "${R}/etc/grub.d/99_lamboot" ]
    echo 'LOADER_TYPE="lamboot"' > "${R}/etc/sysconfig/bootloader"
    lbq install_grub_kernel_hook
    [ ! -e "${R}/etc/grub.d/99_lamboot" ]
    echo 'menuentry x {}' > "${R}/etc/grub.d/99_lamboot"
    lbq remove_grub_kernel_hook
    [ -e "${R}/etc/grub.d/99_lamboot" ]
}

@test "the grub.d script puts nothing into grub.cfg and never fails grub2-mkconfig" {
    installer
    printf '#!/bin/sh\necho "hook says $1"\nexit 1\n' > "${T}/hook"
    chmod +x "${T}/hook"
    grub_kernel_hook_script | sed "s|^hook=.*|hook=${T}/hook|" > "${T}/99"
    local out
    out=$(sh -e "${T}/99" 2>"${T}/err")
    [ -z "$out" ]
    grep -qx 'hook says sync' "${T}/err"
    rm "${T}/hook"
    sh -e "${T}/99"
}

coverage() {
    local rc=0
    kernel_event_coverage || rc=$?
    echo "$rc"
}

@test "coverage: grub2-efi needs the grub.d script; a kernel-install plugin alone covers nothing there" {
    installer
    mkdir -p "$KERNEL_INSTALL_DIR" "${R}/usr/local/bin"
    : > "${KERNEL_INSTALL_DIR}/90-lamboot.install"
    [ "$(coverage)" = 1 ]
    lbq install_grub_kernel_hook
    : > "${R}/usr/local/bin/lamboot-kernel-hook"
    chmod +x "${R}/usr/local/bin/lamboot-kernel-hook"
    [ "$(coverage)" = 0 ]
}

@test "coverage: claimed for Fedora's kernel-install and Debian's postinst.d, not confirmed elsewhere" {
    installer
    rm "${R}/etc/sysconfig/bootloader"
    mkdir -p "$KERNEL_INSTALL_DIR" "${R}/etc/kernel/postinst.d"
    : > "${KERNEL_INSTALL_DIR}/90-lamboot.install"
    : > "${R}/etc/kernel/postinst.d/zz-lamboot"
    printf 'ID=fedora\n' > "${R}/etc/os-release"
    DISTRO_ID=fedora
    [ "$(coverage)" = 0 ]
    for DISTRO_ID in gentoo void alpine slackware; do
        printf 'ID=%s\n' "$DISTRO_ID" > "${R}/etc/os-release"
        [ "$(coverage)" = 2 ]
    done
    rm "${KERNEL_INSTALL_DIR}/90-lamboot.install" "${R}/etc/kernel/postinst.d/zz-lamboot"
    [ "$(coverage)" = 1 ]
    mkdir -p "${R}/etc/apt/apt.conf.d" "${R}/var/lib/dpkg"
    DISTRO_ID=debian
    [ "$(coverage)" = 1 ]
    : > "${R}/etc/kernel/postinst.d/zz-lamboot"
    [ "$(coverage)" = 0 ]
}

@test "installer: an --update that changed nothing sees the entries in /boot before and after" {
    installer
    entry "${R}/boot/loader/entries" "$NEW"
    BLS_INSTALL_DIR="" IS_CHROOT=1 SYSTEMD_UNIT_DIR="${R}/units"
    local before
    before=$(managed_state_fingerprint)
    BLS_INSTALL_DIR="${R}/boot/loader/entries"
    [ "$before" = "$(managed_state_fingerprint)" ]
}

@test "a Fedora that has openSUSE's settings file is told about Fedora's kernels, not openSUSE's" {
    load_installer
    set +u
    OPT_ROOT="$R"
    printf 'ID=fedora\nPRETTY_NAME="Fedora Linux 43"\n' > "${R}/etc/os-release"
    DISTRO_ID=fedora
    KERNEL_INSTALL_DIR="${R}/usr/lib/kernel/install.d"
    mkdir -p "$KERNEL_INSTALL_DIR"
    : > "${KERNEL_INSTALL_DIR}/90-lamboot.install"
    local type
    for type in grub2-bls grub2-efi; do
        echo "LOADER_TYPE=${type}" > "${R}/etc/sysconfig/bootloader"
        kernel_event_coverage
        [ "$KERNEL_EVENT" = kernel-install ]
        [ -z "$(opensuse_loader_type "$R")" ]
        ! entries_follow_root "$R"
    done
}

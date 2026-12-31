#!/usr/bin/env bats
#
# The entries after a restore of an older state (Timeshift, snapper-rollback),
# openSUSE with LOADER_TYPE=lamboot, GRUB's kernel options there, and --remove
# for entries of earlier versions.
#
# flexibility: the restored kernel gets an entry and the missing one loses its
#   own, at the next start or as soon as Timeshift is done.
# security: nothing changes on a start from a snapshot or a read-only root, or
#   where another tool keeps the entries, and nobody else's entry is removed.

load helper

HOOK="${BATS_TEST_DIRNAME}/../../lamboot-kernel-hook"
OLD=6.14.0-37-generic
NEW=7.0.0-14-generic
MID=032f2a6a88c44586818482b579dd4f01

setup() {
    setup_mock_path
    mock_findmnt_mountinfo
    T="$BATS_TEST_TMPDIR"
    R="${T}/root"
    E="${T}/esp"
    mkdir -p "${R}/boot" "${R}/etc/kernel/postinst.d" "${R}/etc/default" "${E}/EFI/LamBoot" "${E}/loader/entries"
    : > "${R}/etc/kernel/postinst.d/zz-lamboot"
    echo "$MID" > "${R}/etc/machine-id"
    printf 'ID=linuxmint\nID_LIKE="ubuntu debian"\nPRETTY_NAME="Linux Mint 22.3"\n' > "${R}/etc/os-release"
    BTRFS_MP="$R" btrfs_root_shape at-subvolume
    printf '#!/usr/bin/env bash\necho %s\n' "$OLD" > "${MOCK_BIN}/uname"
    chmod +x "${MOCK_BIN}/uname"
}

kernel() {
    mkdir -p "${R}/usr/lib/modules/$1/kernel"
    : > "${R}/boot/vmlinuz-$1"
    : > "${R}/boot/initrd.img-$1"
}

# entry DIR VERSION [OPTIONS] [LINUX]
entry() {
    mkdir -p "$1"
    printf '# Written by lamboot-install\ntitle      Linux Mint 22.3 (%s)\nversion    %s\nmachine-id %s\nsort-key   linuxmint\nlinux      %s\ninitrd     /boot/initrd.img-%s\noptions    %s\n' \
        "$2" "$2" "$MID" "${4:-/boot/vmlinuz-$2}" "$2" "${3:-root=UUID=aa ro rootflags=subvol=@ quiet}" \
        > "$1/linuxmint-$2.conf"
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
    # The root is mounted at the test tree.
    findmnt() {
        local a
        local -a args=()
        for a in "$@"; do [ "$a" = / ] && a="$R"; args+=("$a"); done
        command findmnt "${args[@]}"
    }
}

names() { ls "${E}/loader/entries" | tr '\n' ' '; }

# The state a Timeshift restore leaves: The older kernel, the newer one's entry.
restored_state() {
    load_hook
    kernel "$OLD"
    entry "${E}/loader/entries" "$NEW"
}

@test "start check: the restored kernel gets an entry, the missing one loses its own" {
    restored_state
    lb do_start_check
    [ "$status" -eq 0 ]
    [ "$(names)" = "linuxmint-${OLD}.conf " ]
    grep -qx 'options    root=UUID=aa ro rootflags=subvol=@ quiet' "${E}/loader/entries/linuxmint-${OLD}.conf"
}

@test "start check: entries that fit the system are left alone" {
    load_hook
    kernel "$OLD"
    kernel "$NEW"
    entry "${E}/loader/entries" "$OLD"
    lb do_start_check
    [ "$(names)" = "linuxmint-${OLD}.conf " ]
}

@test "start check: nothing changes on a start from a Timeshift snapshot" {
    restored_state
    MOCK_MOUNTINFO="37 1 0:33 /timeshift-btrfs/snapshots/2026-12-27_10-00-00/@ ${R} rw - btrfs /dev/vda3 rw,subvol=/timeshift-btrfs/snapshots/2026-12-27_10-00-00/@"
    lb do_start_check
    [ "$(names)" = "linuxmint-${NEW}.conf " ]
}

@test "start check: nothing changes with a read-only root, an overlay, or another subvolume than the entries name" {
    restored_state
    local shape
    for shape in "/@ ${R} ro - btrfs /dev/vda3 ro,subvol=/@" \
        "/ ${R} rw - overlay overlay rw" \
        "/@rescue ${R} rw - btrfs /dev/vda3 rw,subvol=/@rescue" \
        "/@/.snapshots/4/snapshot ${R} rw - btrfs /dev/vda3 rw,subvol=/@/.snapshots/4/snapshot"; do
        export MOCK_MOUNTINFO="37 1 0:33 ${shape}"
        lb do_start_check
        [ "$(names)" = "linuxmint-${NEW}.conf " ]
    done
}

@test "start check: does nothing where another tool keeps the entries or none were asked for" {
    restored_state
    printf 'ID=fedora\n' > "${R}/etc/os-release"
    lb do_start_check
    [ "$(names)" = "linuxmint-${NEW}.conf " ]
    printf 'ID=debian\n' > "${R}/etc/os-release"
    mkdir -p "${R}/etc/lamboot" "${R}/usr/share/libalpm/scripts"
    echo 'no_bls=1' > "${R}/etc/lamboot/install-options"
    lb do_start_check
    [ "$(names)" = "linuxmint-${NEW}.conf " ]
    rm "${R}/etc/lamboot/install-options"
    : > "${R}/usr/share/libalpm/scripts/limine-mkinitcpio-install"
    lb do_start_check
    [ "$(names)" = "linuxmint-${NEW}.conf " ]
    rm "${R}/usr/share/libalpm/scripts/limine-mkinitcpio-install"
    : > "${MOCK_BIN}/proxmox-boot-tool"
    chmod +x "${MOCK_BIN}/proxmox-boot-tool"
    lb do_start_check
    [ "$(names)" = "linuxmint-${NEW}.conf " ]
    rm "${MOCK_BIN}/proxmox-boot-tool"
    lb do_start_check
    [ "$(names)" = "debian-${OLD}.conf " ]
}

@test "sync: an entry whose vmlinuz-linux now holds another version gives way to that one's" {
    load_hook
    kernel "$OLD"
    : > "${R}/boot/vmlinuz-linux"
    image_kernel_version() { case "$2" in *-linux) echo "$OLD" ;; *) echo "${2##*/vmlinuz-}" ;; esac; }
    entry "${E}/loader/entries" "$NEW" x /boot/vmlinuz-linux
    entry "${E}/loader/entries" "$OLD"
    lb do_sync
    [ "$(names)" = "linuxmint-${OLD}.conf " ]
}

@test "restored: with rsync the running root is synced" {
    restored_state
    lb do_restored
    [ "$status" -eq 0 ]
    [ "$(names)" = "linuxmint-${OLD}.conf " ]
}

@test "restored: with btrfs the running system's entries are left to a chroot of the restored one" {
    restored_state
    export MOCK_FS_UUID=aa TS_SNAPSHOT_PATH="${R}/run/timeshift/backup/timeshift-btrfs/snapshots/x"
    printf '#!/usr/bin/env bash\necho "$@" > %s\n' "${T}/unshare" > "${MOCK_BIN}/unshare"
    chmod +x "${MOCK_BIN}/unshare"
    mktemp() { mkdir -p "${T}/work" && echo "${T}/work"; }
    lb do_restored
    [ "$status" -eq 0 ]
    grep -q -- "-m --propagation private .* restored-in ${T}/work" "${T}/unshare"
    [ "$(names)" = "linuxmint-${NEW}.conf " ]
}

@test "restored: a state from before LamBoot loses the entry without a kernel, and says so" {
    restored_state
    rm "${R}/etc/kernel/postinst.d/zz-lamboot"
    ! has_lamboot
    entry "${E}/loader/entries" "$OLD"
    printf 'title Other\nlinux /boot/vmlinuz-gone\n' > "${E}/loader/entries/other.conf"
    local said
    said=$(do_restored_without_lamboot 2>&1)
    [ "$(names)" = "linuxmint-${OLD}.conf other.conf " ]
    [[ "$said" == *"run lamboot-install again"* ]]
}

@test "restored: any trace of LamBoot leaves the entries to its own rules" {
    restored_state
    has_lamboot
    rm "${R}/etc/kernel/postinst.d/zz-lamboot"
    mkdir "${R}/etc/lamboot"
    # As an earlier --remove can leave it.
    if has_lamboot; then return 1; fi
    : > "${R}/etc/lamboot/install-options"
    has_lamboot
}

@test "GRUB's options: only what changed goes to the entries, and the manifest follows" {
    load_hook
    kernel "$OLD"
    entry "${E}/loader/entries" "$OLD" "root=UUID=aa ro mitigations=auto splash=silent added=1"
    local f="${E}/loader/entries/linuxmint-${OLD}.conf"
    echo "sha256:$(sha256sum "$f" | cut -d' ' -f1)  loader/entries/${f##*/}" > "${E}/EFI/LamBoot/.install-manifest"
    export GRUB_CMDLINE_LINUX="" GRUB_CMDLINE_LINUX_DEFAULT='mitigations=auto splash=silent'
    lb do_grub_options
    grep -qx 'options    root=UUID=aa ro mitigations=auto splash=silent added=1' "$f"
    export GRUB_CMDLINE_LINUX='console=ttyS0 root=/dev/x' GRUB_CMDLINE_LINUX_DEFAULT='mitigations=off splash=silent \$vt'
    refresh_pcrlock() { echo "pcrlock $*" >> "${T}/pcrlock"; }
    lb do_grub_options
    grep -qx 'options    root=UUID=aa ro splash=silent added=1 console=ttyS0 mitigations=off' "$f"
    [ "$(cat "${T}/pcrlock")" = "pcrlock generate" ]
    grep -q "^sha256:$(sha256sum "$f" | cut -d' ' -f1)  " "${E}/EFI/LamBoot/.install-manifest"
}

@test "GRUB's options: /etc/kernel/cmdline, where there is one, decides" {
    load_hook
    kernel "$OLD"
    entry "${E}/loader/entries" "$OLD" "root=UUID=aa quiet"
    mkdir -p "${R}/etc/lamboot"
    echo ' quiet' > "${R}/etc/lamboot/grub-cmdline"
    echo 'root=UUID=aa quiet' > "${R}/etc/kernel/cmdline"
    export GRUB_CMDLINE_LINUX_DEFAULT='splash'
    lb do_grub_options
    grep -qx 'options    root=UUID=aa quiet' "${E}/loader/entries/linuxmint-${OLD}.conf"
}

@test "openSUSE with LOADER_TYPE=lamboot: the entries follow the root" {
    load_hook
    mkdir -p "${R}/etc/sysconfig"
    echo 'LOADER_TYPE="lamboot"' > "${R}/etc/sysconfig/bootloader"
    echo 'ID_LIKE="suse opensuse"' >> "${R}/etc/os-release"
    BTRFS_MP="$R" btrfs_root_shape opensuse-snapshot
    kernel "$OLD"
    lb do_add "$OLD"
    [ -f "${R}/boot/loader/entries/linuxmint-${OLD}.conf" ]
    [ -z "$(names)" ]
}

installer() {
    load_installer
    set +u
    OPT_ROOT="$R" ESP="$E" OPT_DRY_RUN=0 OPT_NO_BLS=0 OPT_KEEP_ENTRIES=0
    DISTRO_ID=linuxmint ENTRY_TOKEN=linuxmint
}

@test "--remove: entries of earlier versions go, with or without a sort-key; others stay" {
    installer
    local d="${E}/loader/entries"
    printf 'title      Arch Linux (1.0)\nversion    1.0\nmachine-id %s\nsort-key   linuxmint\nlinux      /vmlinuz-linux\ninitrd     /initramfs-linux.img\noptions    root=x\n' "$MID" > "${d}/linuxmint-1.0.conf"
    printf 'title      Debian (2.0)\nversion    2.0\nmachine-id %s\nlinux      /boot/vmlinuz-2.0\noptions    root=x\n' "$MID" > "${d}/linuxmint-2.0.conf"
    printf 'title Own\nversion 3.0\nmachine-id %s\nlinux /boot/vmlinuz-3.0\n' "$MID" > "${d}/linuxmint-3.0.conf"
    printf 'title      Other (4.0)\nversion    4.0\nmachine-id ffff\nsort-key   linuxmint\nlinux      /x\noptions    y\n' > "${d}/linuxmint-4.0.conf"
    lbq remove_hook_written_entries
    [ "$(names)" = "linuxmint-3.0.conf linuxmint-4.0.conf " ]
}

@test "installer: the Timeshift restore hook goes where Timeshift is, and --remove takes it" {
    installer
    lbq install_timeshift_restore_hook
    [ ! -e "${R}/etc/timeshift" ]
    mkdir -p "${R}/etc/timeshift"
    lbq install_timeshift_restore_hook
    local f="${R}/etc/timeshift/restore-hooks.d/50-lamboot"
    [ -x "$f" ]
    grep -q '"\$hook" restored' "$f"
    lbq remove_timeshift_restore_hook
    [ ! -e "$f" ]
    mkdir -p "${f%/*}"
    echo '#!/bin/sh' > "$f"
    lbq remove_timeshift_restore_hook
    [ -e "$f" ]
}

debian_grub() {
    installer
    mkdir -p "${R}/etc/apt/apt.conf.d" "${R}/var/lib/dpkg" "${R}/etc/grub.d" "${R}/etc/default/grub.d"
    printf 'GRUB_CMDLINE_LINUX_DEFAULT="quiet splash"\nGRUB_CMDLINE_LINUX=""\n' > "${R}/etc/default/grub"
    echo 'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX console=ttyS0"' > "${R}/etc/default/grub.d/50-cloud.cfg"
    OPT_PROXMOX_HOST=0
}

@test "Debian: the grub.d script carries options only, records grub.d too, and --remove takes both" {
    debian_grub
    lbq install_grub_kernel_hook
    local f="${R}/etc/grub.d/99_lamboot"
    [ -x "$f" ]
    grep -q '"\$hook" grub-options' "$f"
    ! grep -q '"\$hook" sync' "$f"
    grep -qx ' console=ttyS0 quiet splash' "${R}/etc/lamboot/grub-cmdline"
    lbq remove_grub_kernel_hook
    [ ! -e "$f" ]
    [ ! -e "${R}/etc/lamboot" ]
}

@test "Debian: no grub.d script without GRUB's settings, without entries or on Proxmox" {
    debian_grub
    OPT_NO_BLS=1
    lbq install_grub_kernel_hook
    [ ! -e "${R}/etc/grub.d/99_lamboot" ]
    OPT_NO_BLS=0 OPT_PROXMOX_HOST=1
    lbq install_grub_kernel_hook
    [ ! -e "${R}/etc/grub.d/99_lamboot" ]
    OPT_PROXMOX_HOST=0
    rm "${R}/etc/default/grub"
    lbq install_grub_kernel_hook
    [ ! -e "${R}/etc/grub.d/99_lamboot" ]
}

@test "Debian: the script never fails update-grub and puts nothing into grub.cfg" {
    debian_grub
    printf '#!/bin/sh\necho "hook says $1"\nexit 1\n' > "${T}/hook"
    chmod +x "${T}/hook"
    grub_kernel_hook_script options-only | sed "s|^hook=.*|hook=${T}/hook|" > "${T}/99"
    local out
    out=$(sh -e "${T}/99" 2>"${T}/err")
    [ -z "$out" ]
    [ "$(cat "${T}/err")" = "hook says grub-options" ]
    rm "${T}/hook"
    sh -e "${T}/99"
}

@test "GRUB's options: nothing changes from a snapshot, or where LamBoot isn't installed" {
    load_hook
    kernel "$OLD"
    entry "${E}/loader/entries" "$OLD" "root=UUID=aa rootflags=subvol=@ quiet"
    mkdir -p "${R}/etc/lamboot"
    echo ' quiet' > "${R}/etc/lamboot/grub-cmdline"
    export GRUB_CMDLINE_LINUX_DEFAULT='splash'
    local at="$MOCK_MOUNTINFO"
    export MOCK_MOUNTINFO="37 1 0:33 /timeshift-btrfs/snapshots/x/@ ${R} rw - btrfs /dev/vda3 rw,subvol=/timeshift-btrfs/snapshots/x/@"
    lb do_grub_options
    grep -q ' quiet$' "${E}/loader/entries/linuxmint-${OLD}.conf"
    export MOCK_MOUNTINFO="$at"
    rmdir "${E}/EFI/LamBoot"
    lb do_grub_options
    grep -q ' quiet$' "${E}/loader/entries/linuxmint-${OLD}.conf"
}

@test "the start check runs from lamboot-mark-success" {
    grep -q '^ExecStartPost=-/usr/local/bin/lamboot-kernel-hook start-check$' \
        "${BATS_TEST_DIRNAME}/../../../systemd/lamboot-mark-success.service"
}

#!/usr/bin/env bats
#
# Kernels where LamBoot has no reader: Inside LUKS, on md arrays, on a
# filesystem or a volume layout it can't open.
#
# flexibility: The layouts it does read (plain partitions, the ESP or XBOOTLDR at
#   /boot, md RAID1, a linear root volume, btrfs mounted at its
#   default subvolume or at the one rootflags= names) and every stack that can't be determined go on as before.
# security: When nothing could start, an unattended run ends with 9 and writes
#   nothing, a run by hand leaves the boot default, the fallback loader and other
#   loaders alone, and --update never takes anything away.
#
# The lsblk, lvs and btrfs output was captured on Debian (util-linux 2.41.5)
# from throwaway loop images, apart from the cases marked "constructed".

bats_require_minimum_version 1.5.0

load cli_helper

setup() {
    cli_setup
    export ROOT MOCK_FS=ext4 MOCK_SRC=/dev/mapper/root MOCK_FSROOT=/
    export MOCK_BOOT_SRC="" MOCK_BOOT_FS=ext4 MOCK_STACK="" MOCK_SEGTYPE="" MOCK_DEFAULT="ID 5 (FS_TREE)"
    export MOCK_BTRFS_DF=$'Data, single: total=8.00MiB, used=0.00B\nSystem, DUP: total=8.00MiB, used=16.00KiB\nMetadata, DUP: total=32.00MiB, used=144.00KiB'
    export MOCK_BTRFS_SHOW=$'\tdevid    1 size 334.00MiB used 88.00MiB path /dev/vda2'
    cat > "${MOCK_BIN}/mountpoint" <<'EOS'
#!/usr/bin/env bash
p="${@: -1}"
[ "$p" = "$ROOT" ] && exit 0
[ "$p" = "$ROOT/boot" ] && [ -n "$MOCK_BOOT_SRC" ] && exit 0
exit 1
EOS
    cat > "${MOCK_BIN}/findmnt" <<'EOS'
#!/usr/bin/env bash
p="${@: -1}"
src="$MOCK_SRC" fs="$MOCK_FS"
[ "$p" = "$ROOT/boot" ] && { src="$MOCK_BOOT_SRC"; fs="$MOCK_BOOT_FS"; }
case " $* " in
    *" --mountpoint "*)
        case "$p" in "$ROOT") ;; "$ROOT/boot") [ -n "$MOCK_BOOT_SRC" ] || exit 1 ;; *) exit 1 ;; esac
        case " $* " in *" SOURCE "*) echo "$src" ;; *) echo "$p" ;; esac ;;
    *" SOURCE,UUID,FSTYPE,OPTIONS "*) echo "$src 5f1d7c1a-0000-4000-8000-0000000000aa $fs rw" ;;
    *" FSROOT "*) echo "$MOCK_FSROOT" ;;
    *" UUID "*) echo 5f1d7c1a-0000-4000-8000-0000000000aa ;;
    *" SOURCE "*) echo "$src" ;;
    *" FSTYPE "*) echo "$fs" ;;
esac
EOS
    cat > "${MOCK_BIN}/lsblk" <<'EOS'
#!/usr/bin/env bash
case " $* " in *" -s "*) printf '%s\n' "$MOCK_STACK" ;; esac
EOS
    cat > "${MOCK_BIN}/lvs" <<'EOS'
#!/usr/bin/env bash
[ -n "$MOCK_SEGTYPE" ] && printf '  %s\n' "$MOCK_SEGTYPE"
exit 0
EOS
    cat > "${MOCK_BIN}/btrfs" <<'EOS'
#!/usr/bin/env bash
case "$1 $2" in
    "subvolume get-default") printf '%s\n' "$MOCK_DEFAULT" ;;
    "filesystem df") printf '%s\n' "$MOCK_BTRFS_DF" ;;
    "filesystem show") printf '%s\n' "$MOCK_BTRFS_SHOW" ;;
esac
EOS
    chmod +x "${MOCK_BIN}"/{mountpoint,findmnt,lsblk,lvs,btrfs}
}

# node NAME TYPE FSTYPE FSVER — one line of lsblk -s -P output.
node() { printf 'NAME="%s" TYPE="%s" FSTYPE="%s" FSVER="%s"\n' "$@"; }

PART() { node "${1:-vda2}" part "${2:-ext4}" "${3:-1.0}"; node vda disk "" ""; }

luks_root() { node cryptroot crypt ext4 1.0; PART vda2 crypto_LUKS 2; }

md() { # LEVEL VERSION
    node md0 "$1" ext4 1.0
    node vda2 part linux_raid_member "$2"; node vda disk "" ""
    node vdb2 part linux_raid_member "$2"; node vdb disk "" ""
}

entries() { find "${ESP_PATH}/loader/entries" "${ROOT}/boot/loader/entries" -name '*.conf' 2>/dev/null; }

# Nothing on the fake ESP or root changed, and nothing reached the firmware.
refused() {
    local before
    before=$(tree_listing)
    CLI_RUN=-9 cli "$@"
    [[ "$output" == *"LamBoot can't read the kernels in /boot"*"Nothing was changed"*"unified kernel image"* ]]
    [ "$(tree_listing)" = "$before" ]
    [ ! -s "$EBM_LOG" ]
}

goes_ahead() {
    cli "$@"
    [ "$status" -eq 0 ] || [ "$status" -eq 2 ]
    [[ "$output" != *"LamBoot can't read the kernels"* ]]
    [ -n "$(entries)" ]
}

@test "sec: a LUKS root with /boot inside it is refused with 9, nothing written" {
    MOCK_STACK=$(luks_root)
    refused
}

@test "sec: a dry run refuses the same way" {
    MOCK_STACK=$(luks_root)
    refused --dry-run
}

@test "sec: --json names the refusal and ends with done 9" {
    MOCK_STACK=$(luks_root)
    CLI_RUN=-9 cli --json
    [[ "$output" == *'"event":"kernels_unreadable"'*'"action":"refused"'* ]]
    [[ "$output" == *'"event":"done","exit_code":9,"exit_name":"kernels_unreadable"'* ]]
}

@test "flex: a LUKS root with a separate plain /boot goes ahead" {
    MOCK_BOOT_SRC=/dev/vda2 MOCK_STACK=$(PART)
    goes_ahead
}

@test "flex: a LUKS root with the ESP mounted at /boot goes ahead" {
    MOCK_STACK=$(luks_root)
    MOCK_BOOT_SRC=/dev/vda1 MOCK_BOOT_FS=vfat
    ESP_PATH="${ROOT}/boot"
    mkdir -p "${ESP_PATH}/EFI"
    goes_ahead
}

@test "sec: a separate /boot inside LUKS is refused" {
    MOCK_BOOT_SRC=/dev/mapper/cryptboot MOCK_STACK=$(luks_root)
    refused
}

@test "sec: LVM on LUKS is refused" {
    MOCK_SEGTYPE=linear
    MOCK_STACK=$(node lbcapvg-root lvm ext4 1.0; node lbcapcr crypt LVM2_member "LVM2 001"
                 node loop0p2 part crypto_LUKS 2; node loop0 loop "" "")
    refused
}

@test "sec: LUKS on LVM is refused" {
    MOCK_STACK=$(node lbcapcr2 crypt ext4 1.0; node lbcapvg-root lvm crypto_LUKS 2
                 node loop2p2 part LVM2_member "LVM2 001"; node loop2 loop "" "")
    refused
}

@test "sec: btrfs on LUKS is refused (constructed)" {
    MOCK_FS=btrfs
    MOCK_STACK=$(node cryptroot crypt btrfs ""; PART vda2 crypto_LUKS 2)
    refused
}

@test "flex: md RAID1 with metadata 1.0 goes ahead" {
    MOCK_SRC=/dev/md0 MOCK_STACK=$(md raid1 1.0)
    goes_ahead
}

@test "flex: md RAID1 with metadata 1.1 goes ahead" {
    MOCK_SRC=/dev/md0 MOCK_STACK=$(md raid1 1.1)
    goes_ahead
}

@test "flex: md RAID1 with metadata 1.2 goes ahead" {
    MOCK_SRC=/dev/md0 MOCK_STACK=$(md raid1 1.2)
    goes_ahead
}

@test "sec: md RAID0 is refused" {
    MOCK_SRC=/dev/md0 MOCK_STACK=$(md raid0 1.2)
    refused
}

@test "flex: a linear root volume named root goes ahead" {
    MOCK_SEGTYPE=linear
    MOCK_STACK=$(node debian--vg-root lvm ext4 1.0; PART vda2 LVM2_member "LVM2 001")
    goes_ahead
}

@test "sec: a root volume by another name is refused" {
    MOCK_SEGTYPE=linear
    MOCK_STACK=$(node lbcapvg-my--data lvm ext4 1.0; PART vda2 LVM2_member "LVM2 001")
    refused
    [[ "$output" == *"logical volume my-data"* ]]
}

@test "flex: a root volume by another name goes ahead when root= names it by path" {
    MOCK_SEGTYPE=linear MOCK_SRC=/dev/mapper/lbcapvg-my--data
    MOCK_STACK=$(node lbcapvg-my--data lvm ext4 1.0; PART vda2 LVM2_member "LVM2 001")
    loader_reads_entry_root
    goes_ahead --kernel-cmdline "root=/dev/mapper/lbcapvg-my--data rw"
    goes_ahead --kernel-cmdline "root=/dev/lbcapvg/my-data rw" --force
}

@test "sec: a root volume by another name is refused when root= is a UUID, or the loader is older" {
    MOCK_SEGTYPE=linear
    MOCK_STACK=$(node lbcapvg-my--data lvm ext4 1.0; PART vda2 LVM2_member "LVM2 001")
    refused --kernel-cmdline "root=/dev/mapper/lbcapvg-my--data rw"
    loader_reads_entry_root
    refused --kernel-cmdline "root=UUID=x rw"
}

@test "sec: a thin root volume is refused" {
    MOCK_SEGTYPE=thin
    MOCK_STACK=$(node lbcapvg-root lvm ext4 1.0; node lbcapvg-pool-tpool lvm "" ""
                 node lbcapvg-pool_tdata lvm "" ""; PART vda2 LVM2_member "LVM2 001")
    refused
}

@test "sec: a volume striped over two disks is refused" {
    MOCK_SEGTYPE=striped
    MOCK_STACK=$(node lbcapvg-root lvm ext4 1.0; node loop1p2 part LVM2_member "LVM2 001"; node loop1 loop "" ""
                 node loop0p2 part LVM2_member "LVM2 001"; node loop0 loop "" "")
    refused
}

@test "flex: a RAID1 volume over two disks goes ahead" {
    MOCK_SEGTYPE=raid1
    MOCK_STACK=$(node lbcapvg-root lvm ext4 1.0
                 node lbcapvg-root_rimage_0 lvm "" ""; node loop0p2 part LVM2_member "LVM2 001"; node loop0 loop "" ""
                 node lbcapvg-root_rimage_1 lvm "" ""; node loop1p2 part LVM2_member "LVM2 001"; node loop1 loop "" "")
    goes_ahead
}

@test "sec: f2fs, bcachefs and reiserfs have no reader" {
    local fs
    for fs in f2fs bcachefs reiserfs; do
        MOCK_FS=$fs MOCK_STACK=$(PART vda2 "$fs" "")
        refused
    done
}

@test "flex: a driver already on the ESP counts as a reader" {
    mkdir -p "${ESP_PATH}/EFI/LamBoot/drivers"
    : > "${ESP_PATH}/EFI/LamBoot/drivers/f2fs_x64.efi"
    MOCK_FS=f2fs MOCK_STACK=$(PART vda2 f2fs "")
    goes_ahead
}

# A root in the subvolume @ with the top level as default, as Ubuntu has it.
btrfs_at_root() {
    MOCK_FS=btrfs MOCK_SRC='/dev/vda2[/@]' MOCK_FSROOT=/@ MOCK_STACK=$(PART vda2 btrfs "")
}

# A loader that goes by an entry's command line says so in its binary.
loader_reads_entry_root() { printf 'LAMBOOT_READS_ENTRY_ROOT=1' >> "${DIST}/EFI/LamBoot/lambootx64.efi"; }

@test "sec: an older loader with root in @ and the top level as default is refused" {
    btrfs_at_root
    refused --kernel-cmdline "root=UUID=x rw rootflags=subvol=@"
    [[ "$output" == *"btrfs subvolume @"* ]]
}

@test "flex: root in @ goes ahead when rootflags= names it" {
    btrfs_at_root
    loader_reads_entry_root
    goes_ahead --kernel-cmdline "root=UUID=x rw rootflags=compress=zstd,subvol=/@"
}

@test "flex: /etc/kernel/cmdline's rootflags= names the subvolume too" {
    btrfs_at_root
    loader_reads_entry_root
    mkdir -p "${ROOT}/etc/kernel"
    echo "root=UUID=x rw rootflags=subvol=@" > "${ROOT}/etc/kernel/cmdline"
    goes_ahead
}

@test "sec: a command line that names no subvolume, or another, is refused" {
    btrfs_at_root
    loader_reads_entry_root
    refused --kernel-cmdline "root=UUID=x rw"
    refused --kernel-cmdline "root=UUID=x rw rootflags=subvol=@old"
}

@test "sec: a separate /boot subvolume that isn't the default is refused" {
    MOCK_BOOT_SRC='/dev/vda2[/@boot]' MOCK_BOOT_FS=btrfs MOCK_FSROOT=/@boot
    MOCK_STACK=$(PART vda2 btrfs "")
    loader_reads_entry_root
    refused --kernel-cmdline "root=UUID=x rw rootflags=subvol=@"
    refused --kernel-cmdline "root=UUID=x rw rootflags=subvol=@boot"
}

@test "flex: btrfs mounted at its default subvolume goes ahead" {
    MOCK_FS=btrfs MOCK_SRC='/dev/vda2[/@]' MOCK_FSROOT=/@ MOCK_STACK=$(PART vda2 btrfs "")
    MOCK_DEFAULT="ID 256 gen 9 top level 5 path @"
    goes_ahead
}

@test "flex: openSUSE's default snapshot goes ahead (constructed)" {
    MOCK_FS=btrfs MOCK_FSROOT=/@/.snapshots/1/snapshot MOCK_STACK=$(PART vda2 btrfs "")
    MOCK_DEFAULT="ID 266 gen 50 top level 265 path @/.snapshots/1/snapshot"
    goes_ahead
}

@test "sec: btrfs RAID0 data is refused" {
    MOCK_FS=btrfs MOCK_STACK=$(PART vda2 btrfs "")
    MOCK_BTRFS_DF=$'Data, RAID0: total=128.00MiB, used=0.00B\nMetadata, RAID1: total=33.38MiB, used=128.00KiB'
    MOCK_BTRFS_SHOW=$'devid    1 size 334.00MiB\ndevid    2 size 334.00MiB'
    refused
}

@test "sec: encrypted ZFS is refused, plain ZFS goes ahead (constructed)" {
    cat > "${MOCK_BIN}/zfs" <<'EOS'
#!/usr/bin/env bash
echo "$MOCK_ENC"
EOS
    chmod +x "${MOCK_BIN}/zfs"
    export MOCK_ENC=aes-256-gcm
    MOCK_FS=zfs MOCK_SRC=rpool/ROOT/pve-1
    refused
    MOCK_ENC=off
    goes_ahead
}

@test "flex: a stack that can't be determined is said and not blocked" {
    MOCK_STACK=""
    cli
    [[ "$output" == *"Can't tell whether LamBoot can read the kernels in /boot"* ]]
    [ -n "$(entries)" ]
}

@test "flex: a UKI on the ESP lets the install go ahead, without entries for /boot" {
    MOCK_STACK=$(luks_root)
    mkdir -p "${ESP_PATH}/EFI/Linux"
    pe_stub "${ESP_PATH}/EFI/Linux/arch-linux.efi" K
    cli
    [[ "$output" == *"It can start the unified kernel image arch-linux.efi"* ]]
    [ -z "$(entries)" ]
    [ -f "${ESP_PATH}/EFI/BOOT/BOOTX64.EFI" ]
}

@test "flex: a UKI that mkinitcpio's preset is about to write counts" {
    MOCK_STACK=$(luks_root)
    mkdir -p "${ROOT}/etc/mkinitcpio.d"
    echo 'default_uki="/boot/efi/EFI/Linux/arch-linux.efi"' > "${ROOT}/etc/mkinitcpio.d/linux.preset"
    cli
    [[ "$output" == *"mkinitcpio writes to /boot/efi/EFI/Linux/arch-linux.efi"* ]]
}

@test "flex: a kernel that an entry names on the ESP counts, as proxmox-boot-tool leaves it (constructed)" {
    MOCK_STACK=$(luks_root)
    mkdir -p "${ESP_PATH}/EFI/proxmox/6.14.8-2-pve" "${ESP_PATH}/loader/entries"
    : > "${ESP_PATH}/EFI/proxmox/6.14.8-2-pve/vmlinuz-6.14.8-2-pve"
    printf 'title Proxmox\nversion 6.14.8-2-pve\nlinux /EFI/proxmox/6.14.8-2-pve/vmlinuz-6.14.8-2-pve\noptions root=ZFS=x\n' \
        > "${ESP_PATH}/loader/entries/proxmox-6.14.8-2-pve.conf"
    cli
    [[ "$output" == *"It can start the kernel on the ESP that proxmox-6.14.8-2-pve.conf names"* ]]
}

@test "sec: an entry whose kernel isn't on the ESP doesn't count" {
    MOCK_STACK=$(luks_root)
    mkdir -p "${ESP_PATH}/loader/entries"
    printf 'linux /boot/vmlinuz-6.1.0-test\n' > "${ESP_PATH}/loader/entries/x.conf"
    refused
}

# By hand: The same functions, with no --root and no --no-prompt.
by_hand() { load_installer; ESP="$ESP_PATH"; ARCH=x86_64; assess_kernel_location() { KERNELS_VERDICT=unreadable; KERNELS_WHY="inside LUKS"; }; unattended_install() { return 1; }; PARTIAL_FAILURE=0; }

@test "sec: run by hand, it installs without the default, the fallback or a replacement" {
    by_hand
    OPT_SET_DEFAULT=1 OPT_SET_DEFAULT_EXPLICIT=1 OPT_FALLBACK=1 OPT_FALLBACK_EXPLICIT=1 OPT_REPLACE=1 OPT_REPLACE_FALLBACK=1 OPT_FORCE=0 OPT_UPDATE=0
    check_kernel_location
    [ "$OPT_SET_DEFAULT$OPT_FALLBACK$OPT_REPLACE$OPT_REPLACE_FALLBACK" = 0000 ]
    [ "$OPT_SET_DEFAULT_EXPLICIT" = 0 ]
    [ "$PARTIAL_FAILURE$SKIP_UNREADABLE_ENTRIES" = 11 ]
}

@test "sec: --force alone still holds the default and the fallback, and says so" {
    by_hand
    OPT_SET_DEFAULT=1 OPT_SET_DEFAULT_EXPLICIT=0 OPT_FALLBACK=1 OPT_FALLBACK_EXPLICIT=0 OPT_REPLACE=0 OPT_FORCE=1 OPT_UPDATE=0
    output=$(check_kernel_location 2>&1)   # The installer defines its own run().
    [[ "$output" == *"isn't made the default"* ]]
    check_kernel_location
    [ "$OPT_SET_DEFAULT$OPT_FALLBACK$SKIP_UNREADABLE_ENTRIES" = 000 ]
}

@test "flex: --force with --make-default does as asked, loudly" {
    by_hand
    OPT_SET_DEFAULT=1 OPT_SET_DEFAULT_EXPLICIT=1 OPT_FALLBACK=0 OPT_FALLBACK_EXPLICIT=0 OPT_REPLACE=0 OPT_FORCE=1 OPT_UPDATE=0
    output=$(check_kernel_location 2>&1)
    [[ "$output" == *"This system won't start through it"* ]]
    check_kernel_location
    [ "$OPT_SET_DEFAULT" = 1 ]
}

@test "sec: --update of an installed LamBoot warns, and keeps the default where it is" {
    MOCK_STACK=$(luks_root)
    cli_installed
    cli --update
    [ "$status" -ne 9 ]
    [[ "$output" == *"LamBoot is already installed, so the update goes ahead"* ]]
    [ -n "$(entries)" ]
}

@test "flex: --update doesn't demote a LamBoot that's first already" {
    by_hand
    lamboot_is_first_in_bootorder() { return 0; }
    OPT_UPDATE=1 HAS_EXISTING=1 OPT_SET_DEFAULT=1 OPT_SET_DEFAULT_EXPLICIT=0 OPT_FALLBACK=0 OPT_FORCE=0
    check_kernel_location
    [ "$OPT_SET_DEFAULT$PARTIAL_FAILURE$SKIP_UNREADABLE_ENTRIES" = 100 ]
}

@test "sec: --update with nothing installed is refused before it looks at the kernels" {
    MOCK_STACK=$(luks_root)
    cli --update
    [ "$status" -eq 7 ]
    [ ! -e "$(installed_loader)" ]
}

# An install from before the check: Made on a readable layout, then updated.
cli_installed() {
    local stack="$MOCK_STACK"
    MOCK_STACK=$(PART)
    cli
    MOCK_STACK="$stack"
}

@test "sec: the volume names match the ones lamboot-core opens" {
    local core ours
    core=$(awk '/const LV_NAME_CANDIDATES/{f=1;next} f&&/\];/{exit} f' "${BATS_TEST_DIRNAME}/../../../lamboot-core/src/main.rs" \
        | grep -o '^ *"[^"]*"' | tr -d ' "' | sort)
    ours=$(sed -n 's/^readonly LAMBOOT_LV_NAMES="\(.*\)"$/\1/p' "$LAMBOOT_INSTALL" | tr ' ' '\n' | sort)
    [ -n "$core" ] && [ "$core" = "$ours" ]
}

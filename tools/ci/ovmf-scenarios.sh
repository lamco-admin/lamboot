#!/usr/bin/env bash
# Boot LamBoot in OVMF through a handful of scripted situations and check what
# it did from its serial log and what it left on the ESP.
#
# usage: tools/ci/ovmf-scenarios.sh PATH/TO/lambootx64.efi PATH/TO/vmlinuz
#        tools/ci/ovmf-scenarios.sh PATH/TO/lambootaa64.efi PATH/TO/arm64-vmlinuz
#
# The architecture comes from the loader's file name. For aarch64 the machine
# is QEMU's "virt" under AAVMF, emulated unless the host is aarch64 with KVM.
# QEMU_BIN, FW_CODE and FW_VARS override the emulator and the firmware files.
#
# The smoke test beside this one checks that LamBoot starts. These check
# behaviour that compiling and the host tests can't reach, each one a case
# that went wrong on a real or virtual machine before 0.17.0:
#
#   shared-kernel   two entries naming one kernel are both listed
#   exit-trap       an entry whose kernel refuses to start hands back to
#                   LamBoot, which starts the other entry
#   sb-required     secure_boot_required with Secure Boot off holds the menu
#   no-loader-dir   the trust log is written on an ESP with no /loader
#   iso-file        an ISO under /isos is offered, and the ESP stays writable
#                   after it is mounted (needs xorriso; skipped without it)
#   nx-enforced     under firmware that enforces strict NX on every memory type
#                   (the "secboot.strictnx" builds), the kernel still starts
#                   and the native loader's W^X pass applies (skipped when the
#                   firmware build isn't installed)
#   pcrlock-predict, pcrlock-predict-uki, pcrlock-predict-sb
#                   under swtpm, a boot extends PCR 4, 5 and 12 with what
#                   lamboot-pcrlock predicted for the ESP, for a kernel entry,
#                   a UKI and a signed kernel under Secure Boot; and
#                   measured_boot = false leaves one event in each (x86_64
#                   only; needs swtpm and systemd-pcrlock)
#   tpm-measure     under swtpm (TPM 2.0), the TPM sees LamBoot extend PCR 4,
#                   PCR 5 with the policy and BLS entry digests, and PCR 12 with
#                   the command line digest (skipped without swtpm)
#   windows-bootnext
#                   Windows is started by the firmware through BootNext, without
#                   LamBoot before it, and directly when that can't be asked for or
#                   the firmware keeps ignoring it (x86_64 only; needs grub-mkimage,
#                   sgdisk and virt-fw-vars)
#   chainload-systemd-boot, chainload-grub
#                   a systemd-boot ("EFI Fallback") or GRUB started from the menu
#                   reads its own configuration from its volume and starts a kernel
#                   (systemd-boot needs virt-fw-vars and SYSTEMD_BOOT or
#                   systemd-boot-efi; GRUB needs grub-mkimage and its x86_64-efi
#                   modules; each skipped without them)
#   handoff-count   GRUB boots leave the crash counter where it was, Linux boots
#                   never marked good around them still reach the threshold, and a
#                   loader that returns an error stays counted (needs grub-mkimage,
#                   virt-fw-vars and, for the error, systemd's addon stub)
#   grub-exit       leaving GRUB with `exit` comes back to a menu that waits (x86_64
#                   only; needs grub-mkimage and virt-fw-vars)
#   shim-chain      with Secure Boot on, shim starts LamBoot and the GRUB LamBoot
#                   chainloads verifies the kernel through shim (needs sbsign,
#                   virt-fw-vars, and Debian's signed shim, GRUB and kernel, named
#                   by SHIM, SIGNED_GRUB and SIGNED_KERNEL where they differ), and again
#                   with OLD_SHIM, a shim before 16, when it's given. A second
#                   shim that comes back with an error returns to LamBoot (needs
#                   ukify and systemd's add-on stub)
#   shim-pcr4       under shim, PCR 4 is the same whatever else is in the menu, and the
#                   menu marks an image without a signature (x86_64 only; needs what
#                   shim-chain needs but GRUB, and swtpm)
#   shim-uki        under shim, a signed UKI starts though the kernel inside has no
#                   signature of its own, and PCR 4 and 5 take what
#                   lamboot-pcrlock describes; again with OLD_SHIM (x86_64 only;
#                   needs ukify, sbattach, swtpm and systemd-pcrlock)
#   missed-prompt   with Secure Boot on and a MOK request staged, MokManager's
#                   countdown runs out: The request is gone, shim refuses
#                   LamBoot, and MokManager's "Enroll key from disk" still
#                   enrolls lamboot-certificate.der from the ESP's root, after
#                   which LamBoot starts; with nobody there, the firmware goes on
#                   to the next boot entry (x86_64 only; needs what shim-chain
#                   needs but the kernel, and the MokManager of each shim, named
#                   by MOKMANAGER and OLD_MOKMANAGER)
#   vendor-grub     a GRUB in \EFI\<vendor>\ gets a menu entry that isn't the
#                   default and starts it when named (Debian's signed GRUB,
#                   named by SIGNED_GRUB where it differs); shim-chain repeats it
#                   under Secure Boot, through the vendor's shim
#   crash-loop      with the crash counter preset to the threshold, the fallback
#                   entry starts instead of the default (needs virt-fw-vars)
#   no-entries      an ESP with LamBoot and nothing to boot reaches the
#                   recovery screen (run-qemu-no-entries.sh, unattended)
#   native-pe       the native PE loader verifies and loads an image named by a
#                   BLS entry, and the verify and load events carry one digest
#                   (run-qemu-native-pe-harness.sh, with no key sent)
#   md-boot-1.2, md-boot-1.0, lvm-boot-md, md-esp
#                       /boot, a volume group and the ESP on a software RAID mirror
#   ext4-boot, btrfs-boot, xfs-boot, erofs-boot, squashfs-boot, cramfs-boot
#                   an entry and its kernel on a second partition of that
#                   filesystem are found and started through LamBoot's own reader
#                   (run-qemu-ext4-backend-test.sh, on a disk built on the spot
#                   instead of a captured distro disk; needs sgdisk and the
#                   filesystem's mkfs tool, each skipped without it)
#   xfs-boot-ostree, btrfs-boot-ostree
#                   the same on an ostree-style XFS or btrfs partition, where
#                   /loader is a symlink to /loader.1, so the entry is reached
#                   through a symlinked directory and its kernel sits under /ostree
#   btrfs-boot-snapper
#                   what the openSUSE Leap 16.1 installer makes: a btrfs whose default
#                   subvolume is a snapper snapshot, not ID 5, with /boot in it and the
#                   kernel two symlinks away (one of them leaving /boot); the entry is on
#                   the ESP, and decoys in the top level and in @ fail the scenario if the
#                   reader opens the wrong subvolume (needs mkfs.btrfs 6.12 or newer;
#                   MKFS_BTRFS_SUBVOL names one)
#   lvm-boot, lvm-boot-two-areas, lvm-boot-ubuntu-lv
#                   an entry, kernel and initrd on an ext4 logical volume of an LVM2
#                   physical volume that fills a second partition, found and started
#                   through LamBoot's LVM reader; the second case has two metadata
#                   areas and only the newer one (the second) names the volume
#                   (needs sgdisk, cpio, busybox, the LVM2 tools, and a kernel with
#                   its modules for the guest the PV is made in (lvm-guest.sh);
#                   LVM_GUEST_KERNEL and LVM_GUEST_MODULES name them when the
#                   running kernel's aren't readable; skipped without them)
#   zfs-boot, zfs-boot-label0, zfs-boot-mirror
#                   a real OpenZFS boot pool on a GPT disk, as created, with its
#                   first label zeroed, and as a mirror with one disk missing:
#                   its entries are found, the kernel starts through the
#                   /vmlinuz symlink and the initrd through /initrd.img
#                   (x86_64 only; the images are too large for the repository,
#                   so LAMBOOT_ZFS_BOOT_IMAGES names the directory that holds
#                   them, and each case is skipped without it or zstd)
#   signed-pe       the loader signed by tools/sign-lamboot.sh (throwaway key,
#                   SBAT section added) still starts with Secure Boot off
#                   (the signed-*-diag and nosb-diag harnesses; x86_64 only;
#                   needs sbsign and llvm-objcopy)
#   secure-boot     with Secure Boot enforcing and only a throwaway certificate
#                   enrolled, the signed loader starts and the unsigned one is
#                   refused by the firmware (run-qemu-secureboot.sh and
#                   run-qemu-sb-headless.sh; x86_64 only; needs virt-fw-vars)
#
#   snapshot-timeshift, snapshot-snapper, snapshot-outside
#                   the Snapshots submenu on a btrfs with Timeshift or Snapper
#                   snapshots (needs mkfs.btrfs 6.12 or newer)
#   btrfs-boot-at, btrfs-boot-at-inside, btrfs-boot-rootfs, btrfs-boot-subvolid
#                   a btrfs laid out as Ubuntu and Debian lay it out: the system
#                   and its /boot in @ or @rootfs, the default subvolume the top
#                   level (needs mkfs.btrfs 6.12 or newer)
#
#   default-entry   default_entry, then default_pattern over it, pick the entry;
#                   without them loader.conf's default line does
#   newest-kernel   with nothing chosen, the newer of two kernels of one root=
#                   starts though the older one's machine ID lists it first
#   fallback-order  after the default fails, fallback_order names what starts
#   boot-counting   booting a +N entry on the ESP takes a try off its file name
#   uki-boot-counting
#                   the same for a +N UKI, on the native loader and the
#                   firmware routes (needs ukify and the systemd EFI stub)
#   uki-entry       a .conf entry's uki and profile start that profile; the
#                   guest's bootctl agrees with LamBoot's identifiers, set-default
#                   works and the random seed changes (needs ukify, the systemd
#                   EFI stub, busybox and bootctl)
#   uki-addons      a started UKI's stub takes the add-ons and credentials
#                   beside it, on the native loader, the firmware routes and
#                   another volume, as under systemd-boot (compared by command
#                   line, initrd files and PCR 4, 11, 12 and 13 under swtpm); a
#                   .conf entry's extra files; and under Secure Boot, with a
#                   throwaway db key and under shim, an unsigned add-on changes
#                   nothing. Add-ons of an entry need the stub of systemd 263 or
#                   later (UKI_STUB, ADDON_STUB, SYSTEMD_BOOT name them); with
#                   an older one the entry is expected to be refused. x86_64
#                   only; needs ukify, busybox, cpio, sgdisk, swtpm, sbsign,
#                   virt-fw-vars, llvm-objcopy
#   discovery-kinds Windows, GRUB, rEFInd, a UKI and a module are found, and a
#                   denylist hides them
#   other-disks     Windows on a second disk's ESP is listed, isn't the default,
#                   starts when named, directly or through a firmware entry
#                   LamBoot writes for it, and other_disks = false leaves it out
#   esp-mirror      a mirrored ESP's loader is listed once
#   second-lamboot  another LamBoot on a second disk isn't offered
#   xbootldr-uki    a UKI on XBOOTLDR starts by default and is boot counted there
#                   (the last four need grub-mkimage and sgdisk, the UKI one
#                   ukify and the EFI stub; x86_64 only)
#   menu-keys       Down and Enter pick an entry, and a key stops the countdown
#                   (keys go in through the QEMU monitor)
#   editor-text, editor-gui
#                   `e` opens the selected entry's command line, over a serial
#                   console in the text menu and from the keyboard in the
#                   graphical one: The edited line is what the kernel gets, in
#                   boot.json and in the trust log, Escape changes nothing and
#                   the next start has the entry's own line again
#   editor-tpm      PCR 12 takes the edited line, once (skipped without swtpm)
#   editor-off      [menu] editor = "off" offers no editor
#   editor-uki      without Secure Boot a UKI takes an edited line (needs ukify
#                   and the systemd EFI stub)
#   editor-secure-boot
#                   under Secure Boot there's no editor by default or for a UKI,
#                   and editor = "always" starts an edited line (needs what
#                   secure-boot needs; the UKI case needs ukify too)
#   default-key     `d` stores the selected entry in LoaderEntryDefault, a later
#                   boot starts it, and `d` again removes it (keys over serial)
#   serial-keys     a terminal's Delete, Insert, Page Up and F key sequences
#                   start nothing, and the menu goes on taking keys
#   watchdog        a key at the menu turns the firmware watchdog off, and an
#                   entry that hangs once selected is still reset (five minutes)
#   host-state      SMBIOS strings, the fw_cfg blob and a VM generation ID are
#                   read; boot.json, boot.log and the NVRAM variables are left
#                   (x86_64 only; the NVRAM part needs virt-fw-vars)
#   screen-keep, screen-native
#                   OVMF gives no EDID, so test-efi/ installs one that names
#                   1280x1024: By default the firmware's mode stays, and with
#                   [menu] console_mode = "native" the kernel's framebuffer is
#                   1280x1024, after LamBoot reconnected the console (x86_64
#                   only; the test programs need gcc)
#   bli-variables   the guest reads LoaderFeatures, LoaderKeyboardLayout (the
#                   layout comes from test-efi/) and LoaderPcrSMBIOS, and PCR 1
#                   of the swtpm log has the digests of its SMBIOS types 1, 2
#                   and 11, or none with measured_boot = false (x86_64 only;
#                   needs gcc, busybox, cpio and swtpm)
#   factory-reset   LoaderFactoryResetVariables asks: y erases the loader's and
#                   systemd's variables and restarts, n keeps them (x86_64
#                   only; needs virt-fw-vars, busybox and cpio)
#   sysfail         with an ESRT from test-efi/ that records a failed firmware
#                   update, LoaderEntrySysFail starts (x86_64 only; needs gcc,
#                   virt-fw-vars, busybox and cpio)
#   pcr-driver      a driver is measured into PCR 2 by the firmware and leaves
#                   PCR 4 alone (x86_64 only; needs gcc, busybox, cpio and swtpm)
#
# The harnesses at the repository root that this script does not replace stay
# manual, and each one says why in its own header:
#   run-qemu.sh                    opens a window and a serial console that never end
#   run-qemu-secureboot.sh         needs the production key and a GTK display
#   run-qemu-signed-*-diag.sh      one-off diagnosis of the 0.11.x signing bug
#                                  (the production key); signed-pe covers its check
#   run-qemu-nosb-diag.sh          reads an image only run-qemu-secureboot.sh makes
#   run-qemu-unsigned-diag.sh      same diagnosis; every scenario here boots the
#                                  unsigned loader
#   run-qemu-ext4-backend-test.sh  needs distro disk fixtures from the test fleet
#
# REQUIRE_ALL=1 turns a skipped scenario into a failure.
# SCENARIOS names the ones to run, space separated (default: all), for example
# SCENARIOS="trap nx-enforced". The trap scenario covers shared-kernel and
# exit-trap, which share one boot.
#
# Secure Boot is off throughout and no key is pressed. Nothing needs root.
# Uses KVM when /dev/kvm is usable and plain emulation otherwise. A boot ends
# as soon as the line it's waiting for appears, so a slow emulated aarch64 run
# takes as long as the firmware and kernel need and no longer.
# SC2317: the mkfs_* and menu_* functions run through names handed to
# volume_boot and boot_during. SC2054: commas in the arrays are part of QEMU's
# option syntax. SC2015: the firmware check is a plain guard.
# shellcheck disable=SC2317,SC2054,SC2015
set -euo pipefail
# mkfs.vfat lives in sbin, which a plain user PATH often lacks.
PATH="$PATH:/usr/sbin:/sbin"
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

efi="${1:?usage: $0 PATH/TO/lambootx64.efi PATH/TO/vmlinuz}"
kernel="${2:?usage: $0 PATH/TO/lambootx64.efi PATH/TO/vmlinuz}"
case "$(basename "$efi")" in
    *aa64*)
        arch=aarch64 boot_name=BOOTAA64.EFI efi_suffix=aa64 console=ttyAMA0
        # The arm64 stub carries on without an initrd it was told to load, but
        # gives up on a device tree it can't read.
        refuse='dtb=\nope.dtb'
        qemu="${QEMU_BIN:-qemu-system-aarch64}"
        code="${FW_CODE:-/usr/share/AAVMF/AAVMF_CODE.no-secboot.fd}"
        vars_template="${FW_VARS:-/usr/share/AAVMF/AAVMF_VARS.fd}"
        machine=(-machine virt -cpu cortex-a57)
        strict_code="${FW_CODE_STRICTNX:-/usr/share/AAVMF/AAVMF_CODE.secboot.strictnx.fd}"
        strict_machine=()
        # The no-secboot AAVMF build leaves out TCG2, so LamBoot finds no TPM.
        tpm_code="${FW_CODE_TPM:-/usr/share/AAVMF/AAVMF_CODE.secboot.fd}"
        tpm_device=tpm-tis-device
        sb_code="" sb_vars_template=""
        ;;
    *)
        arch=x86_64 boot_name=BOOTX64.EFI efi_suffix=x64 console=ttyS0
        refuse='initrd=\nope.img'
        qemu="${QEMU_BIN:-qemu-system-x86_64}"
        code="${FW_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}"
        vars_template="${FW_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}"
        machine=(-machine q35 -vga none)
        strict_code="${FW_CODE_STRICTNX:-/usr/share/OVMF/OVMF_CODE_4M.secboot.strictnx.fd}"
        # The secboot builds keep their variables in SMM-protected flash.
        strict_machine=(-machine smm=on -global driver=cfi.pflash01,property=secure,value=on)
        tpm_code="${FW_CODE_TPM:-$code}"
        tpm_device=tpm-tis
        sb_code="${FW_CODE_SB:-/usr/share/OVMF/OVMF_CODE_4M.secboot.fd}"
        # The Microsoft-enrolled template: a PK is enrolled, so Secure Boot enforces.
        sb_vars_template="${FW_VARS_SB:-/usr/share/OVMF/OVMF_VARS_4M.ms.fd}"
        ;;
esac
[ -r "$code" ] && [ -r "$vars_template" ] || { echo "firmware not found: $code, $vars_template" >&2; exit 2; }
[ -r "$efi" ] || { echo "no such binary: $efi" >&2; exit 2; }
[ -r "$kernel" ] || { echo "kernel not readable: $kernel" >&2; exit 2; }

accel=()
wait_secs=90
slow=1
if [ -w /dev/kvm ] && [ "$(uname -m)" = "$arch" ]; then
    accel=(-enable-kvm -cpu host)
    wait_secs=40
elif [ "$arch" = aarch64 ]; then
    # A whole aarch64 machine emulated on another architecture is slow.
    wait_secs=420
    slow=4
fi

# WAIT_SECS replaces the per-boot limit, to see whether a slow boot only needs longer.
wait_secs="${WAIT_SECS:-$wait_secs}"

work=$(mktemp -d "${TMPDIR:-/var/tmp}/lamboot-scenarios.XXXXXX")
# KEEP_WORK=1 leaves the images and serial logs behind and says where.
if [ -n "${KEEP_WORK:-}" ]; then echo "work directory: $work"; else trap 'rm -rf "$work"' EXIT; fi
failed=0
# set -e ends the script without a word otherwise.
trap 'echo "FAIL: stopped at line ${LINENO}: ${BASH_COMMAND}" >&2' ERR

# new_esp NAME: an ESP image with LamBoot as the removable-media loader.
new_esp() {
    local img="${work}/$1.img"
    dd if=/dev/zero of="$img" bs=1M count=96 status=none
    mkfs.vfat -n LAMBOOT "$img" >/dev/null
    mmd -i "$img" ::/EFI ::/EFI/BOOT ::/EFI/LamBoot
    mcopy -i "$img" "$efi" "::/EFI/BOOT/${boot_name}"
    printf '%s\n' "$img"
}

# entry IMG FILE TITLE OPTIONS: a BLS entry for the kernel at /vmlinuz.
entry() {
    local img="$1" file="$2" title="$3" options="$4" tmp="${work}/entry.conf"
    mdir -i "$img" ::/loader >/dev/null 2>&1 || mmd -i "$img" ::/loader ::/loader/entries
    mdir -i "$img" ::/vmlinuz >/dev/null 2>&1 || mcopy -i "$img" "$kernel" ::/vmlinuz
    printf 'title %s\nversion 1\nlinux /vmlinuz\noptions %s\n' "$title" "$options" > "$tmp"
    mcopy -i "$img" "$tmp" "::/loader/entries/${file}"
}

policy() {
    local img="$1" tmp="${work}/policy.toml"
    printf '%b' "$2" > "$tmp"
    mcopy -o -i "$img" "$tmp" ::/EFI/LamBoot/policy.toml
}

lamboot_guid=4c414d42-4f4f-5400-0000-000000000001
loader_guid=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
shim_guid=605dab50-e046-4300-abb6-3dd810dd8b23

# preset_vars OUT "NAME GUID HEXDATA"...: the variable store template with these
# non-volatile variables in it.
preset_vars() {
    local out="$1"
    shift
    python3 -I - "${out}.json" "$@" <<'PYEOF'
import json, sys
variables = []
for spec in sys.argv[2:]:
    name, guid, data = spec.split()
    variables.append({"name": name, "guid": guid, "attr": 7, "data": data})
with open(sys.argv[1], "w") as out:
    json.dump({"version": 2, "variables": variables}, out)
PYEOF
    virt-fw-vars --input "$vars_template" --output "$out" --set-json "${out}.json" >/dev/null 2>&1
}

# boot NAME [SECONDS [PATTERN]]: run the image; the serial log is
# ${work}/NAME.serial. With a PATTERN the boot ends a few seconds after it
# shows up on the serial console, without one it runs the whole time.
# boot_monitor, when set, is the QEMU monitor to open (see press_keys).
# boot_serial, when set, is a socket for the serial console, so that keys can be
# typed into it (see serial_keys); the log is the same file.
# boot_second, when set, is a second disk, on the port after the first.
# boot_code and boot_vars, when set, replace the firmware and the variable
# store template, boot_image replaces the disk (so a second boot can reuse
# an image under a new log name) and boot_extra adds QEMU arguments, for this
# one boot; boot_during, when set, names a function that
# runs once the pattern has appeared and the machine is still up.
boot_code="" boot_extra=() boot_during="" boot_vars="" boot_image="" boot_monitor="" boot_serial="" boot_second=""
boot() {
    local name="$1" secs="${2:-$wait_secs}" pattern="${3:-}" waited=0 pid
    # A boot with a line to wait for ends when the line is there, so a slow
    # machine gets three times the limit and a fast one loses nothing.
    [ -z "$pattern" ] || secs=$((secs * 3))
    cp "${boot_vars:-$vars_template}" "${work}/${name}.vars"
    local serial=(-serial file:"${work}/${name}.serial")
    [ -z "$boot_serial" ] || serial=(-chardev "socket,id=ser0,path=${boot_serial},server=on,wait=off,logfile=${work}/${name}.serial" -serial chardev:ser0)
    local second=()
    [ -z "$boot_second" ] || second=(-drive "format=raw,file=${boot_second}")
    "$qemu" "${machine[@]}" "${accel[@]}" "${boot_extra[@]}" -m 1024 \
        -drive if=pflash,format=raw,readonly=on,file="${boot_code:-$code}" \
        -drive if=pflash,format=raw,file="${work}/${name}.vars" \
        -drive format=raw,file="${boot_image:-${work}/${name}.img}" "${second[@]}" \
        -net none -display none -monitor "${boot_monitor:-none}" -no-reboot \
        "${serial[@]}" </dev/null >/dev/null 2>"${work}/${name}.qemu.err" &
    pid=$!
    while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt "$secs" ]; do
        if [ -n "$pattern" ] && grep -a -q -- "$pattern" "${work}/${name}.serial" 2>/dev/null; then
            sleep 3
            [ -z "$boot_during" ] || "$boot_during" "$name" || true
            break
        fi
        sleep 1
        waited=$((waited + 1))
    done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    boot_code="" boot_extra=() boot_during="" boot_vars="" boot_image="" boot_monitor="" boot_serial="" boot_second=""
}

want() {
    [ -z "${SCENARIOS:-}" ] && return 0
    case " ${SCENARIOS} " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

ok()   { echo "ok: $1"; }
# A scenario that can't run is a pass on a developer machine and a failure in
# CI, where a missing package would otherwise hide a check for good.
skip() {
    echo "skip: $1"
    [ -z "${REQUIRE_ALL:-}" ] || { echo "FAIL: REQUIRE_ALL is set and $1" >&2; failed=1; }
}
fail() {
    echo "FAIL: $1" >&2
    echo "--- ${2} serial (last 25 lines) ---" >&2
    tail -n 25 "${work}/${2}.serial" 2>/dev/null | cut -c1-200 >&2 || true
    failed=1
}
has() { grep -a -q -- "$2" "${work}/$1.serial"; }

# --- shared-kernel and exit-trap, in one boot --------------------------------
# z-bad sorts first and is the default. It names a file that doesn't exist
# (an initrd on x86_64, a device tree on aarch64), so the kernel's EFI stub
# gives up and calls Exit.
if want trap; then
    img=$(new_esp trap)
    entry "$img" z-bad.conf "Bad entry" "console=${console} lbbad ${refuse}"
    entry "$img" a-good.conf "Good entry" "console=${console} lbgood panic=0"
    policy "$img" 'version = 1\n'
    boot trap "$wait_secs" "ommand line: console=${console} lbgood"
    if has trap 'Found 2 boot entries'; then ok "shared-kernel: both entries on one kernel are listed"
    else fail "shared-kernel: expected two boot entries" trap; fi
    # x86_64 prints "Command line:", arm64 only "Kernel command line:".
    if has trap "'Bad entry' failed to start" && has trap "ommand line: console=${console} lbgood"; then
        ok "exit-trap: the failing entry came back and the other one started"
    else fail "exit-trap: expected the bad entry to fail and the good one to start" trap; fi
fi

# --- sb-required --------------------------------------------------------------
if want sb-required; then
    img=$(new_esp sbreq)
    entry "$img" a.conf "Entry" "console=${console} panic=0"
    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n[security]\nsecure_boot_required = true\n'
    boot sbreq $((25 * slow))
    if has sbreq 'secure_boot_required' && ! has sbreq 'Linux version'; then
        ok "sb-required: the menu is held and no kernel starts"
    else fail "sb-required: expected a held menu and no kernel" sbreq; fi
fi

# --- no-loader-dir ------------------------------------------------------------
if want no-loader-dir; then
    img=$(new_esp noloader)
    boot noloader $((20 * slow))
    if mcopy -n -i "$img" ::/loader/boot-trust.log "${work}/noloader.trust" 2>/dev/null \
        && grep -q '"event":"boot_start"' "${work}/noloader.trust" \
        && ! has noloader 'trust-log append failed'; then
        ok "no-loader-dir: the trust log is written"
    else fail "no-loader-dir: expected /loader/boot-trust.log on the ESP" noloader; fi
fi

# --- iso-file -----------------------------------------------------------------
if want iso-file; then
    if command -v xorriso >/dev/null 2>&1; then
        mkdir -p "${work}/tree/casper" "${work}/ird"
        cp "$kernel" "${work}/tree/casper/vmlinuz"
        (cd "${work}/ird" && echo marker > lamboot-test && find . | cpio -o -H newc 2>/dev/null | gzip > "${work}/tree/casper/initrd")
        xorriso -as mkisofs -quiet -V LBTESTISO -o "${work}/test.iso" "${work}/tree" 2>/dev/null
        img=$(new_esp iso)
        mmd -i "$img" ::/isos
        mcopy -i "$img" "${work}/test.iso" ::/isos/test.iso
        policy "$img" 'version = 1\n[boot-from-iso]\nenabled = true\n'
        boot iso "$wait_secs" 'image_loaded_native'
        if has iso 'ISO Path A resolved' && has iso 'image_loaded_native' && ! has iso 'trust-log append failed'; then
            ok "iso-file: the ISO's kernel is loaded and the ESP stays writable"
        else fail "iso-file: expected the ISO kernel loaded and no failed trust-log write" iso; fi
    else
        skip "iso-file (xorriso not installed)"
    fi
fi

# --- nx-enforced --------------------------------------------------------------
# The firmware's strict NX policy makes every data and allocation memory type
# non-executable, so a loader that runs code from pages it didn't mark
# executable faults. The native PE loader stages the kernel itself, so booting
# a kernel through it under this firmware is the end-to-end W^X test. The
# unit tests only cover the plan.
if want nx-enforced; then
    if [ -r "$strict_code" ]; then
        img=$(new_esp nx)
        entry "$img" a.conf "Entry" "console=${console} lbnx panic=0"
        policy "$img" 'version = 1\n'
        boot_code="$strict_code" boot_extra=("${strict_machine[@]}")
        boot nx "$wait_secs" "ommand line: console=${console} lbnx"
        if has nx "ommand line: console=${console} lbnx" && ! has nx 'W^X: applied.*failed' \
            && { has nx 'W^X: applied to image' || has nx 'W^X: memory-attribute protocol unavailable'; }; then
            if has nx 'W^X: applied to image'; then ok "nx-enforced: the kernel started and the W^X pass applied under strict NX"
            else ok "nx-enforced: the kernel started under strict NX (firmware has no memory-attribute protocol, so no W^X pass)"; fi
        else fail "nx-enforced: expected the kernel to start with the W^X pass applied" nx; fi
    else
        skip "nx-enforced (no strict-NX firmware at ${strict_code})"
    fi
fi

# The guest prints what reached it: the command line, the files systemd-stub
# put in /.extra and PCRs 4, 11, 12 and 13.
addons_guest() {
    local root="${work}/addons-root"
    mkdir -p "$root"/{bin,proc,sys,dev}
    cp "$(command -v busybox)" "$root/bin/busybox"
    cat > "$root/init" <<'INIT'
#!/bin/busybox sh
/bin/busybox --install -s /bin
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev
sleep 2
echo "LB-CMDLINE $(cat /proc/cmdline)"
for f in $(find /.extra -type f 2>/dev/null | sort); do echo "LB-EXTRA $f $(cat "$f" | head -c 16)"; done
for n in 4 11 12 13; do
    [ -r /sys/class/tpm/tpm0/pcr-sha256/$n ] && echo "LB-PCR $n $(cat /sys/class/tpm/tpm0/pcr-sha256/$n)"
done
echo LB-DONE
poweroff -f
INIT
    chmod +x "$root/init"
    (cd "$root" && find . | cpio -o -H newc --quiet | gzip) > "$1"
}

# tpm_start NAME: the next boot gets a fresh swtpm, under the firmware boot_code names. tpm_stop NAME then writes
# the PCR extends it saw to NAME.extends.
tpm_start() {
    local state="${work}/tpm-$1"
    mkdir -p "$state"
    swtpm_setup --tpm2 --tpmstate "$state" --createek --overwrite --config /dev/null >/dev/null 2>&1
    swtpm socket --tpm2 --tpmstate dir="$state" --ctrl type=unixio,path="${state}/ctrl.sock" \
        --log file="${state}/swtpm.log",level=20 --pid file="${state}/swtpm.pid" --daemon
    boot_extra+=(-chardev "socket,id=chrtpm,path=${state}/ctrl.sock"
                 -tpmdev emulator,id=tpm0,chardev=chrtpm -device "${tpm_device},tpmdev=tpm0")
}
tpm_stop() {
    local state="${work}/tpm-$1"
    if [ -r "${state}/swtpm.pid" ]; then kill "$(cat "${state}/swtpm.pid")" 2>/dev/null || true; fi
    python3 -I "${script_dir}/swtpm-pcr-extends.py" "${state}/swtpm.log" > "${work}/$1.extends" || true
}
tpm_ready() { [ -r "$tpm_code" ] && command -v swtpm >/dev/null 2>&1 && command -v swtpm_setup >/dev/null 2>&1; }

# tpm_boot NAME IMG: boot_code, boot_vars and boot_extra as set, under a fresh swtpm.
tpm_boot() {
    tpm_start "$1"
    boot_image="$2" boot "$1" "$wait_secs" "LB-DONE"
    tpm_stop "$1"
    grep -a '^LB-' "${work}/$1.serial" | tr -d '\r' > "${work}/$1.guest" || true
}

# extends NAME PCR: the digests PCR took.
extends() { grep "^extend $2 " "${work}/$1.extends" | cut -d' ' -f3; }

# same_extends NAME OTHER PCR...: both boots gave each PCR the same digests.
same_extends() {
    local ours="$1" theirs="$2" n same=0
    shift 2
    for n in "$@"; do
        [ "$(extends "$ours" "$n")" = "$(extends "$theirs" "$n")" ] && continue
        echo "PCR $n ${theirs}: $(extends "$theirs" "$n" | cut -c1-12 | tr '\n' ' ') ${ours}: $(extends "$ours" "$n" | cut -c1-12 | tr '\n' ' ')" >&2
        same=1
    done
    return "$same"
}

# --- tpm-measure --------------------------------------------------------------
# swtpm logs every command the machine sends it, so the check reads what
# LamBoot extended from that log (tools/ci/swtpm-pcr-extends.py). The PCRs
# can't be read back: they vanish when QEMU exits, and swtpm serves only the
# channel QEMU holds. Expected: PCR 5 takes the digest of policy.toml and of
# the BLS entry text, and PCR 12 takes the digest of the command line, and
# nothing else extends PCR 12.
if want tpm-measure; then
    if ! [ -r "$tpm_code" ]; then
        skip "tpm-measure (no TPM-capable firmware at ${tpm_code})"
    elif command -v swtpm >/dev/null 2>&1 && command -v swtpm_setup >/dev/null 2>&1; then
        mkdir -p "${work}/tpm"
        # swtpm daemonizes into /, so every path it gets is absolute.
        swtpm_setup --tpm2 --tpmstate "${work}/tpm" --createek --overwrite --config /dev/null >/dev/null 2>&1
        swtpm socket --tpm2 --tpmstate dir="${work}/tpm" \
            --ctrl type=unixio,path="${work}/tpm/ctrl.sock" \
            --log file="${work}/tpm/swtpm.log",level=20 \
            --pid file="${work}/tpm/swtpm.pid" --daemon
        img=$(new_esp tpm)
        entry "$img" a.conf "Entry" "console=${console} lbtpm panic=0"
        policy "$img" 'version = 1\n'
        boot_code="$tpm_code"
        boot_extra=(-chardev "socket,id=chrtpm,path=${work}/tpm/ctrl.sock"
                    -tpmdev emulator,id=tpm0,chardev=chrtpm
                    -device "${tpm_device},tpmdev=tpm0")
        boot tpm "$wait_secs" "ommand line: console=${console} lbtpm"
        # swtpm normally exits when QEMU hangs up, and removes its pid file.
        if [ -r "${work}/tpm/swtpm.pid" ]; then kill "$(cat "${work}/tpm/swtpm.pid")" 2>/dev/null || true; fi
        python3 -I "$(dirname "${BASH_SOURCE[0]}")/swtpm-pcr-extends.py" "${work}/tpm/swtpm.log" > "${work}/tpm.extends" || true
        mcopy -n -i "$img" ::/loader/entries/a.conf "${work}/tpm.entry"
        mcopy -n -i "$img" ::/EFI/LamBoot/policy.toml "${work}/tpm.policy"
        sha_entry=$(sha256sum < "${work}/tpm.entry" | cut -d' ' -f1)
        sha_policy=$(sha256sum < "${work}/tpm.policy" | cut -d' ' -f1)
        # PCR 12 starts at zero and LamBoot extends it once.
        want12=$(python3 -I -c 'import hashlib,sys; c=(sys.argv[1] + "\0").encode("utf-16-le"); print(hashlib.sha256(bytes(32)+hashlib.sha256(c).digest()).hexdigest())' "console=${console} lbtpm panic=0")
        if has tpm 'TPM 2.0: available, measured boot enabled' \
            && grep -q "^extend 5 ${sha_policy}$" "${work}/tpm.extends" \
            && grep -q "^extend 5 ${sha_entry}$" "${work}/tpm.extends" \
            && grep -q '^extend 4 ' "${work}/tpm.extends"; then
            ok "tpm-measure: the TPM saw PCR 5 take policy.toml and the BLS entry, and PCR 4 take images"
        else
            echo "--- extends the TPM saw ---" >&2; cut -c1-80 "${work}/tpm.extends" >&2
            fail "tpm-measure: expected PCR 4 and PCR 5 extends with the policy and entry digests (entry ${sha_entry}, policy ${sha_policy})" tpm
        fi
        if [ "$(grep -c '^extend 12 ' "${work}/tpm.extends")" = 1 ] && grep -q "^pcr 12 ${want12}$" "${work}/tpm.extends"; then
            ok "tpm-measure: PCR 12 is the digest of the command line, extended once"
        else
            fail "tpm-measure: PCR 12 isn't the single extend of the command line digest (${want12})" tpm
        fi
    else
        skip "tpm-measure (swtpm not installed)"
    fi
fi

# --- pcrlock-predict, pcrlock-predict-uki, pcrlock-predict-sb --------------------
# tools/lamboot-pcrlock describes an ESP with the real systemd-pcrlock, and one
# boot of that ESP under swtpm has to extend PCR 4, 5 and 12 with exactly what
# the component files predict, in their order, beside the firmware's own events.

# predict_matches NAME PCR: the component digests of PCR in component order
# against what the boot extended, the firmware's fixed events left out.
predict_matches() {
    python3 -I - "${work}/$1.lib/pcrlock.d" "${work}/$1.extends" "$2" <<'PYEOF'
import glob, hashlib, json, os, sys
components, log, pcr = sys.argv[1], sys.argv[2], int(sys.argv[3])
firmware = {hashlib.sha256(e).hexdigest() for e in (
    bytes(4), b"Calling EFI Application from Boot Option", b"Returning from EFI Application from Boot Option",
    b"Exit Boot Services Invocation", b"Exit Boot Services Returned with Success")}
want = []
for name in sorted(os.listdir(components)):
    path = os.path.join(components, name)
    variants = sorted(glob.glob(path + "/*.pcrlock")) if os.path.isdir(path) else [path]
    records = []
    for variant in variants:
        if variant.endswith(".pcrlock"):
            with open(variant) as f:
                records += [r for r in json.load(f).get("records", []) if r["pcr"] == pcr]
    want += [d["digest"] for r in records for d in r["digests"] if d["hashAlg"] == "sha256"]
with open(log) as f:
    saw = [l.split()[2] for l in f if l.startswith(f"extend {pcr} ")]
saw = [d for d in saw if d not in firmware]
if want != saw or not want:
    print(f"PCR {pcr}: predicted {[d[:12] for d in want]}, the TPM took {[d[:12] for d in saw]}", file=sys.stderr)
    sys.exit(1)
PYEOF
}

# predict_boot NAME IMG LOADER PATTERN PCR...: describe IMG, boot it, compare.
# boot_code, boot_vars and boot_extra as set.
predict_boot() {
    local name="$1" img="$2" loader="$3" pattern="$4" tree="${work}/$1.esp" pcr bad=0
    shift 4
    mkdir -p "$tree" "${work}/${name}.lib"
    mcopy -s -n -i "$img" '::/*' "$tree/"
    mkdir -p "${tree}/EFI/LamBoot"
    cp "$loader" "${tree}/EFI/LamBoot/lamboot${efi_suffix}.efi"
    LAMBOOT_PCRLOCK_SECURE_BOOT="${predict_sb:-0}" \
    LAMBOOT_PCRLOCK_VARLIB="${work}/${name}.lib" LAMBOOT_PCRLOCK_TPM=/nonexistent \
        "${script_dir}/../lamboot-pcrlock" --root "$tree" --esp "$tree" --no-policy generate \
        > "${work}/${name}.pcrlock.log" 2>&1 || true
    tpm_start "$name"
    boot_image="$img" boot "$name" "$wait_secs" "$pattern"
    tpm_stop "$name"
    for pcr in "$@"; do predict_matches "$name" "$pcr" || bad=1; done
    if has "$name" "$pattern" && [ "$bad" = 0 ]; then
        ok "${name}: the boot extended PCR $* as lamboot-pcrlock predicted"
    else
        cat "${work}/${name}.pcrlock.log" >&2
        fail "${name}: the event log differs from the prediction" "$name"
    fi
}

pcrlock_ready() {
    local name="$1" p
    if [ "$arch" != x86_64 ]; then echo "n/a: ${name} (x86_64 only)"; return 1; fi
    for p in "${SYSTEMD_PCRLOCK:-}" /usr/lib/systemd/systemd-pcrlock /lib/systemd/systemd-pcrlock; do
        [ -n "$p" ] && [ -x "$p" ] && tpm_ready && return 0
    done
    skip "${name} (needs swtpm, TPM firmware and systemd-pcrlock)"
    return 1
}

if want pcrlock-predict && pcrlock_ready pcrlock-predict; then
    img=$(new_esp pcrconf)
    entry "$img" a.conf "Entry" "console=${console} lbpred panic=0"
    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
    printf 'default a*\n' > "${work}/pred.loader.conf"
    mcopy -o -i "$img" "${work}/pred.loader.conf" ::/loader/loader.conf
    boot_code="$tpm_code" predict_boot pcrlock-predict "$img" "$efi" "ommand line: console=${console} lbpred" 4 5 12
    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n[security]\nmeasured_boot = false\n'
    boot_code="$tpm_code"
    tpm_boot_name=pcrlock-off
    tpm_start "$tpm_boot_name"
    boot_image="$img" boot "$tpm_boot_name" "$wait_secs" "ommand line: console=${console} lbpred"
    tpm_stop "$tpm_boot_name"
    off=$(python3 -I -c 'import hashlib; print(hashlib.sha256(b"LamBoot: Measured boot off").hexdigest())')
    # One event each, and the only other extends are the firmware's own.
    if has "$tpm_boot_name" 'policy.toml turns measured boot off' \
        && [ "$(extends "$tpm_boot_name" 5 | grep -c "^${off}$")" = 1 ] \
        && [ "$(extends "$tpm_boot_name" 12)" = "$off" ] \
        && [ "$(extends "$tpm_boot_name" 4 | grep -c "^${off}$")" = 1 ] \
        && [ "$(extends "$tpm_boot_name" 4 | tail -n 1)" = "$off" ] \
        && [ "$(extends "$tpm_boot_name" 5 | grep -c .)" -lt "$(extends pcrlock-predict 5 | grep -c .)" ]; then
        ok "pcrlock-predict: measured_boot = false leaves one event in PCR 4, 5 and 12 and measures nothing else"
    else
        cut -c1-80 "${work}/${tpm_boot_name}.extends" >&2
        fail "pcrlock-predict: expected only the 'measured boot off' events with measured_boot = false" "$tpm_boot_name"
    fi
fi

if want pcrlock-predict-uki && pcrlock_ready pcrlock-predict-uki; then
    ukify="${UKIFY:-$(command -v ukify || echo /usr/lib/systemd/ukify)}"
    uki_stub="${UKI_STUB:-/usr/lib/systemd/boot/efi/linux${efi_suffix}.efi.stub}"
    if [ -r "$uki_stub" ] && [ -r "$ukify" ] && python3 "$ukify" build --linux "$kernel" --stub "$uki_stub" \
            --cmdline "console=${console} lbpreduki panic=0" --output "${work}/pred.efi" >/dev/null 2>&1; then
        img=$(new_esp pcruki)
        mmd -i "$img" ::/EFI/Linux
        mcopy -i "$img" "${work}/pred.efi" ::/EFI/Linux/u.efi
        policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
        # LamBoot passes this image nothing, so PCR 12 takes nothing.
        boot_code="$tpm_code" predict_boot pcrlock-predict-uki "$img" "$efi" "ommand line: console=${console} lbpreduki" 4 5
        if [ -z "$(extends pcrlock-predict-uki 12)" ]; then ok "pcrlock-predict-uki: nothing went into PCR 12"
        else fail "pcrlock-predict-uki: expected no PCR 12 event" pcrlock-predict-uki; fi
    else
        skip "pcrlock-predict-uki (needs ukify and the EFI stub)"
    fi
fi

if want pcrlock-predict-sb && pcrlock_ready pcrlock-predict-sb; then
    if [ ! -r "$sb_code" ] || [ ! -r "$sb_vars_template" ] \
        || ! { command -v sbsign && command -v openssl && command -v virt-fw-vars; } >/dev/null 2>&1; then
        skip "pcrlock-predict-sb (needs sbsign, openssl, virt-fw-vars and Secure Boot firmware)"
    else
        key="${work}/pred.key" crt="${work}/pred.crt"
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=LamBoot CI throwaway db" \
            -keyout "$key" -out "$crt" 2>/dev/null
        sbsign --key "$key" --cert "$crt" --output "${work}/pred-loader.efi" "$efi" >/dev/null 2>&1
        sbsign --key "$key" --cert "$crt" --output "${work}/pred-vmlinuz" "$kernel" >/dev/null 2>&1
        virt-fw-vars --input "$sb_vars_template" --output "${work}/pred.template" \
            --add-db 6fd1a7a6-8e1e-4d4e-9b5b-4f9f3ad2c1a0 "$crt" --sb >/dev/null 2>&1
        img=$(new_esp pcrsb)
        mcopy -o -i "$img" "${work}/pred-loader.efi" "::/EFI/BOOT/${boot_name}"
        mcopy -o -i "$img" "${work}/pred-vmlinuz" ::/vmlinuz
        entry "$img" a.conf "Entry" "console=${console} lbpredsb panic=0"
        policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
        boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/pred.template"
        predict_sb=1 predict_boot pcrlock-predict-sb "$img" "${work}/pred-loader.efi" "ommand line: console=${console} lbpredsb" 4 5 12
        ukify="${UKIFY:-$(command -v ukify || echo /usr/lib/systemd/ukify)}"
        uki_stub="${UKI_STUB:-/usr/lib/systemd/boot/efi/linux${efi_suffix}.efi.stub}"
        if [ -r "$uki_stub" ] && [ -r "$ukify" ] && python3 "$ukify" build --linux "${work}/pred-vmlinuz" \
                --stub "$uki_stub" --cmdline "console=${console} lbpredsbuki panic=0" --secureboot-private-key "$key" \
                --secureboot-certificate "$crt" --output "${work}/pred-sb.efi" >/dev/null 2>&1; then
            img=$(new_esp pcrsbuki)
            mcopy -o -i "$img" "${work}/pred-loader.efi" "::/EFI/BOOT/${boot_name}"
            mmd -i "$img" ::/EFI/Linux
            mcopy -i "$img" "${work}/pred-sb.efi" ::/EFI/Linux/u.efi
            policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
            boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/pred.template"
            predict_sb=1 predict_boot pcrlock-predict-sb-uki "$img" "${work}/pred-loader.efi" \
                "ommand line: console=${console} lbpredsbuki" 4 5
        else
            skip "pcrlock-predict-sb UKI case (needs ukify and the EFI stub)"
        fi
    fi
fi

# --- no-entries ---------------------------------------------------------------
# Nothing to boot is the state a fresh install or a broken update leaves. The
# firmware has to reach the recovery screen and stay there, not reset or hang
# silently.
if want no-entries; then
    img=$(new_esp noentries)
    policy "$img" 'version = 1\n'
    boot noentries "$wait_secs" 'No bootable entries found'
    if has noentries 'No bootable entries found' && ! has noentries 'Linux version'; then
        ok "no-entries: the recovery screen is reached"
    else fail "no-entries: expected the 'No bootable entries found' recovery screen" noentries; fi
fi

# --- native-pe ----------------------------------------------------------------
# A BLS entry whose image is a PE binary (LamBoot's own, standing in for a
# kernel) goes through the native loader. Verification has to come first and
# both events have to carry the digest of the file on the ESP, or the bytes
# could change between the check and the load.
if want native-pe; then
    img=$(new_esp nativepe)
    mmd -i "$img" ::/harness ::/loader ::/loader/entries
    mcopy -i "$img" "$efi" ::/harness/fake-kernel.efi
    printf 'title Harness\nversion 1\nlinux /harness/fake-kernel.efi\noptions console=%s lbpe\n' "$console" > "${work}/pe.conf"
    mcopy -i "$img" "${work}/pe.conf" ::/loader/entries/a.conf
    policy "$img" 'version = 1\n'
    # The console has the event as text, "trust: image_loaded_native path=...".
    boot nativepe "$wait_secs" 'image_loaded_native'
    # The events go to the serial console as text; the digests are in the
    # trust log on the ESP.
    mcopy -n -i "$img" ::/loader/boot-trust.log "${work}/nativepe.trust" 2>/dev/null || : > "${work}/nativepe.trust"
    want_sha=$(sha256sum < "$efi" | cut -d' ' -f1)
    verified_line=$(grep -a -n "\"event\":\"image_verified\".*\"sha256\":\"${want_sha}\"" "${work}/nativepe.trust" | head -1 | cut -d: -f1 || true)
    loaded_line=$(grep -a -n "\"event\":\"image_loaded_native\".*\"sha256\":\"${want_sha}\"" "${work}/nativepe.trust" | head -1 | cut -d: -f1 || true)
    if [ -n "$verified_line" ] && [ -n "$loaded_line" ] && [ "$verified_line" -lt "$loaded_line" ]; then
        ok "native-pe: the image was verified, then loaded natively, both under its own digest"
    else fail "native-pe: expected image_verified then image_loaded_native in the trust log, both with sha256 ${want_sha}" nativepe; fi
fi

# --- ext4-boot, btrfs-boot, xfs-boot -------------------------------------------
# The entry and its kernel live only on a second partition, which LamBoot reads
# with its own reader. The partition carries the plain Linux filesystem type,
# the one real distro installs use, not the discoverable-partition root type.
# Each filesystem is built without root: mkfs fills it from a directory.

# volume_boot NAME TOOL SIZE_MIB MKFS_FUNCTION MOUNT_LINE [GPT_TYPE_CODE [SCENARIO]]
volume_boot() {
    local name="$1" tool="$2" size="$3" mkfs_fn="$4" mounted="$5" type_code="${6:-8300}" scenario="${7:-${1}-boot}" esp tree part disk
    if ! command -v sgdisk >/dev/null 2>&1 || ! command -v "$tool" >/dev/null 2>&1; then
        skip "${scenario} (sgdisk or ${tool} not installed)"
        return
    fi
    esp=$(new_esp "${name}esp")
    policy "$esp" 'version = 1\n'
    tree="${work}/${name}tree" part="${work}/${name}part.img" disk="${work}/${name}.img"
    mkdir -p "${tree}/loader/entries"
    cp "$kernel" "${tree}/vmlinuz"
    printf 'title Volume entry\nversion 1\nlinux /vmlinuz\noptions console=%s lb%s panic=0\n' "$console" "$name" > "${tree}/loader/entries/a.conf"
    truncate -s "${size}M" "$part"
    "$mkfs_fn" "$tree" "$part"
    # mkfs.btrfs -r grows the image to fit its tree, so the partition is cut from what mkfs made, not from the size asked for:
    # a partition shorter than the filesystem drops the file's last extents and the read fails (bug 17).
    size=$((($(stat -c %s "$part") + 1048575) / 1048576))
    dd if=/dev/zero of="$disk" bs=1M count=0 seek=$((size + 110)) status=none
    sgdisk -n 1:2048:+96M -t 1:ef00 -n 2:0:+"${size}"M -t 2:"$type_code" "$disk" >/dev/null
    dd if="$esp" of="$disk" bs=512 seek=2048 conv=notrunc status=none
    dd if="$part" of="$disk" bs=512 seek=$((2048 + 96 * 2048)) conv=notrunc,sparse status=none
    boot "$name" "${volume_wait:-$wait_secs}" "ommand line: console=${console} lb${name}"
    if has "$name" "$mounted" && has "$name" "ommand line: console=${console} lb${name}" \
        && ! has "$name" "Skipping .* partition"; then
        ok "${scenario}: the volume was mounted natively and its entry's kernel started"
    else fail "${scenario}: expected '${mounted}' and the kernel from the entry on that volume" "$name"; fi
}
mkfs_ext4()  { mkfs.ext4 -q -F -L lbvol -d "$1" "$2"; }
mkfs_btrfs() { mkfs.btrfs -q -f -L lbvol -r "$1" "$2" >/dev/null; }
# mkfs.xfs fills a filesystem only from a prototype file that names each source.
mkfs_xfs() {
    {
        printf '/dev/null\n0 0\nd--755 0 0\nloader d--755 0 0\nentries d--755 0 0\n'
        printf 'a.conf ---644 0 0 %s/loader/entries/a.conf\n$\n$\n' "$1"
        printf 'vmlinuz ---644 0 0 %s/vmlinuz\n$\n' "$1"
    } > "${work}/xfs.proto"
    mkfs.xfs -q -f -L lbvol -p "${work}/xfs.proto" "$2"
}
# An ostree boot partition: `loader` is a symlink to the generation directory
# `loader.1` that holds the BLS entries, and the kernel is in a deployment
# directory of its own. A reader that follows a link only at the end of a path
# finds no entry here.
mkfs_xfs_ostree() {
    local conf
    conf=$(<"$1/loader/entries/a.conf")
    printf '%s\n' "${conf/linux \/vmlinuz/linux \/ostree\/default-3f2a9c\/vmlinuz}" > "${work}/xfs-ostree.conf"
    {
        printf '/dev/null\n0 0\nd--755 0 0\nloader l--777 0 0 loader.1\nloader.1 d--755 0 0\nentries d--755 0 0\n'
        printf 'a.conf ---644 0 0 %s\n$\n$\n' "${work}/xfs-ostree.conf"
        printf 'ostree d--755 0 0\ndefault-3f2a9c d--755 0 0\n'
        printf 'vmlinuz ---644 0 0 %s/vmlinuz\n$\n$\n$\n' "$1"
    } > "${work}/xfs-ostree.proto"
    mkfs.xfs -q -f -L lbvol -p "${work}/xfs-ostree.proto" "$2"
}
# The same layout on btrfs, built from a directory with real symlinks, since
# mkfs.btrfs -r copies them.
mkfs_btrfs_ostree() {
    local conf root="${work}/btrfs-ostree-root"
    mkdir -p "${root}/loader.1/entries" "${root}/ostree/default-3f2a9c"
    conf=$(<"$1/loader/entries/a.conf")
    printf '%s\n' "${conf/linux \/vmlinuz/linux \/ostree\/default-3f2a9c\/vmlinuz}" > "${root}/loader.1/entries/a.conf"
    cp "$1/vmlinuz" "${root}/ostree/default-3f2a9c/vmlinuz"
    ln -s loader.1 "${root}/loader"
    mkfs.btrfs -q -f -L lbvol -r "$root" "$2" >/dev/null
}
# FAT on a partition other than the ESP is where an XBOOTLDR /boot lives.
mkfs_fat()      { mkfs.vfat -F 32 "$2" >/dev/null && mcopy -s -i "$2" "$1"/* ::/; }
# LamBoot's own FAT reader is slow (40 s or more for a 12 MiB kernel on a busy KVM host), so this one gets four times the limit and doesn't run under emulation.
# A media byte the FAT specification doesn't know makes EDK II refuse the volume, so that LamBoot's reader takes it.
mkfs_fat_refused() { mkfs_fat "$1" "$2" && printf '\002' | dd of="$2" bs=1 seek=21 conv=notrunc status=none; }
if want xbootldr-boot; then volume_boot xbootldr mkfs.vfat 64 mkfs_fat 'Mounted XBOOTLDR /boot: .*' ea00; fi
if want xbootldr-boot-refused && [ "${#accel[@]}" -eq 0 ]; then echo "n/a: xbootldr-boot-refused (the native FAT reader is too slow to read a kernel under emulation)"; fi
if want xbootldr-boot-refused && [ "${#accel[@]}" -gt 0 ]; then volume_wait=$((wait_secs * 4)) volume_boot xbootldrref mkfs.vfat 64 mkfs_fat_refused 'Mounted XBOOTLDR partition' ea00 xbootldr-boot-refused; fi
mkfs_erofs()    { mkfs.erofs "$2" "$1" >/dev/null; }
mkfs_squashfs() { mksquashfs "$1" "$2" -noappend -quiet >/dev/null; }
mkfs_cramfs()   { mkfs.cramfs "$1" "$2" >/dev/null 2>&1; }
# cramfs holds no file of 16 MiB or more; an arm64 kernel is larger.
if want cramfs-boot && [ "$(stat -c %s "$kernel")" -ge 16777215 ]; then echo "n/a: cramfs-boot (cramfs can't hold a kernel this large)"; fi
if want cramfs-boot && [ "$(stat -c %s "$kernel")" -lt 16777215 ]; then volume_boot cramfs   mkfs.cramfs 64 mkfs_cramfs   'Mounted native media volume'; fi
if want erofs-boot;    then volume_boot erofs    mkfs.erofs 64 mkfs_erofs    'Mounted native media volume'; fi
if want squashfs-boot; then volume_boot squashfs mksquashfs 64 mkfs_squashfs 'Mounted native media volume'; fi
if want ext4-boot;  then volume_boot ext4  mkfs.ext4  128 mkfs_ext4  'Mounted native ext4 volume'; fi
# 128 MiB asked for, and mkfs.btrfs grows it for a kernel of about 32 MiB (an arm64 kernel); volume_boot sizes the partition to match.
if want btrfs-boot; then volume_boot btrfs mkfs.btrfs 128 mkfs_btrfs 'Mounted native btrfs volume'; fi
if want btrfs-boot-ostree; then volume_boot btrfsostree mkfs.btrfs 128 mkfs_btrfs_ostree 'Mounted native btrfs volume' 8300 btrfs-boot-ostree; fi
if want xfs-boot;   then volume_boot xfs   mkfs.xfs   320 mkfs_xfs   'Mounted native XFS volume'; fi
if want xfs-boot-ostree; then volume_boot xfsostree mkfs.xfs 320 mkfs_xfs_ostree 'Mounted native XFS volume' 8300 xfs-boot-ostree; fi

# --- md-boot-1.2, md-boot-1.0 ---------------------------------------------------
# /boot on a software RAID mirror, both halves on one disk. The first half
# dropped out of the array some time ago: Its entry still looks fine and must not
# be offered.
md_boot() {
    local metadata="$1" name="md${1//./}" esp tree half disk size=65
    if ! command -v sgdisk >/dev/null 2>&1 || ! command -v mkfs.ext4 >/dev/null 2>&1; then
        skip "md-boot-${metadata} (sgdisk or mkfs.ext4 not installed)"
        return
    fi
    esp=$(new_esp "${name}esp")
    policy "$esp" 'version = 1\n'
    disk="${work}/${name}.img" tree="${work}/${name}tree"
    mkdir -p "${tree}/loader/entries"
    cp "$kernel" "${tree}/vmlinuz"
    dd if=/dev/zero of="$disk" bs=1M count=0 seek=$((2 * size + 110)) status=none
    sgdisk -n 1:2048:+96M -t 1:ef00 -n 2:0:+"${size}"M -t 2:fd00 -n 3:0:+"${size}"M -t 3:fd00 "$disk" >/dev/null
    dd if="$esp" of="$disk" bs=512 seek=2048 conv=notrunc status=none
    for half in 0 1; do
        printf 'title Mirror entry\nversion 1\nlinux /vmlinuz\noptions console=%s lbhalf%s panic=0\n' "$console" "$half" > "${tree}/loader/entries/a.conf"
        truncate -s 64M "${work}/${name}fs${half}.img"
        mkfs.ext4 -q -F -L lbmirror -d "$tree" "${work}/${name}fs${half}.img"
        python3 -I "${script_dir}/md-member.py" "${work}/${name}half.img" "${work}/${name}fs${half}.img" "$metadata" $((10 + half * 10)) "$half"
        dd if="${work}/${name}half.img" of="$disk" bs=1M seek=$((97 + half * size)) conv=notrunc,sparse status=none
    done
    boot "$name" "$wait_secs" "ommand line: console=${console} lbhalf[01]"
    mcopy -n -i "${disk}@@1048576" ::/loader/boot-trust.log "${work}/${name}.trust" 2>/dev/null || : > "${work}/${name}.trust"
    if has "$name" "ommand line: console=${console} lbhalf1" && grep -a -q 'md_member_left_out.*events=10' "${work}/${name}.trust" \
        && [ "$(grep -a -c '"bls_entries_found".*backend=ext4.*count=1' "${work}/${name}.trust")" = 1 ]; then
        ok "md-boot-${metadata}: the mirror's current half started its kernel, and the one that dropped out wasn't offered"
    else fail "md-boot-${metadata}: expected the kernel of the current half and no entry of the old one" "$name"; fi
}
# The ESP itself on a mirror, which the firmware reads as a plain partition: A
# write would reach one half only, so not a byte of it may change.
md_esp() {
    local esp disk size
    command -v sgdisk >/dev/null 2>&1 || { skip "md-esp (sgdisk not installed)"; return; }
    esp=$(new_esp mdespfs)
    policy "$esp" 'version = 1\n'
    entry "$esp" a+3.conf "Entry" "console=${console} lbmdesp panic=0"
    size=$(($(stat -c %s "$esp") / 1048576))
    truncate -s "${size}M" "$esp"
    disk="${work}/mdesp.img"
    python3 -I "${script_dir}/md-member.py" "${work}/mdespmember.img" "$esp" 1.0 5 0
    dd if=/dev/zero of="$disk" bs=1M count=0 seek=$((size + 10)) status=none
    sgdisk -n 1:2048:+$((size + 1))M -t 1:fd00 "$disk" >/dev/null
    dd if="${work}/mdespmember.img" of="$disk" bs=1M seek=1 conv=notrunc,sparse status=none
    boot mdesp "$wait_secs" "ommand line: console=${console} lbmdesp"
    dd if="$disk" of="${work}/mdespafter.img" bs=1M skip=1 count=$((size + 1)) status=none
    if has mdesp "ommand line: console=${console} lbmdesp" && cmp -s "${work}/mdespmember.img" "${work}/mdespafter.img"; then
        ok "md-esp: LamBoot started from one half of a mirrored ESP and changed nothing on it"
    else fail "md-esp: expected the kernel to start and the partition to be unchanged" mdesp; fi
}
if want md-esp; then md_esp; fi
if want md-boot-1.2; then md_boot 1.2; fi
if want md-boot-1.0; then md_boot 1.0; fi

# --- btrfs-boot-snapper ---------------------------------------------------------
# What the openSUSE Leap 16.1 installer (Agama) makes. One btrfs partition, no
# separate /boot, and its default subvolume isn't the top level (ID 5): the
# installer's snapper helper makes @/.snapshots/1/snapshot the default, so that
# is the "/" that GRUB and LamBoot see. Under it /boot/vmlinuz is a symlink to
# vmlinuz-<version>, which is a symlink to ../usr/lib/modules/<version>/vmlinuz, a
# link that leaves /boot for the same snapshot's /usr. The initrd is a regular
# file. The ESP holds only the shim, GRUB and a small grub.cfg, and Leap writes no
# BLS entry of its own, so the entry is the one lamboot-install puts on the ESP
# (linux /boot/..., a path resolved on the btrfs volume, as on any single-root
# Debian or Ubuntu install).
# A decoy sits at the same /boot paths where a reader that opened the wrong
# subvolume would find it: in the top level itself and in @ (the subvolume the
# installer first made the default, and the one the snapshot sits inside). The
# decoy kernel is the real one with a marker appended, so it starts too but has
# another digest, and its initrd has no /init. The scenario passes only when the
# kernel the trust log shows loaded is the real one's digest and its initrd ran.
# Built with mkfs.btrfs -r and --subvol, no root, as btrfs-boot-ostree is. The
# subvolume ID order and the superblock feature flags (0x363) match the
# installer's image.
btrfs_snapper_boot() {
    local scenario=btrfs-boot-snapper name=btrfssnapper ver=6.12.0-160100.10-default
    local root="${work}/${name}root" snap part disk esp size sha_good sha_bad shown mkfs_help
    local mkfs="${MKFS_BTRFS_SUBVOL:-mkfs.btrfs}"
    if ! command -v sgdisk >/dev/null 2>&1 || ! command -v "$mkfs" >/dev/null 2>&1 || ! command -v cpio >/dev/null 2>&1; then
        skip "${scenario} (sgdisk, mkfs.btrfs or cpio not installed)"
        return
    fi
    mkfs_help=$("$mkfs" --help 2>&1 || true)
    if [[ $mkfs_help != *--subvol* ]]; then
        skip "${scenario} (${mkfs} has no --subvol; btrfs-progs 6.12 or newer is needed, and MKFS_BTRFS_SUBVOL can name one)"
        return
    fi
    snap="${root}/@/.snapshots/1/snapshot"
    mkdir -p "${snap}/boot/grub2/x86_64-efi" "${snap}/usr/lib/modules/${ver}" "${snap}/etc" \
        "${snap}/home" "${snap}/opt" "${snap}/root" "${snap}/srv" "${snap}/usr/local" "${snap}/var" "${snap}/.snapshots" \
        "${root}/@/boot/grub2/x86_64-efi" "${root}/@/boot/grub2/i386-pc" "${root}/@/home" "${root}/@/opt" \
        "${root}/@/root" "${root}/@/srv" "${root}/@/usr/local" "${root}/@/var" "${root}/boot" \
        "${work}/${name}initrd" "${work}/${name}decoyinitrd"
    cp "$kernel" "${snap}/usr/lib/modules/${ver}/vmlinuz"
    : > "${work}/${name}initrd/init"
    (cd "${work}/${name}initrd" && echo init | cpio -o -H newc --quiet | gzip -1) > "${snap}/boot/initrd-${ver}"
    ln -s "../usr/lib/modules/${ver}/vmlinuz" "${snap}/boot/vmlinuz-${ver}"
    ln -s "vmlinuz-${ver}" "${snap}/boot/vmlinuz"
    ln -s "initrd-${ver}" "${snap}/boot/initrd"
    printf 'NAME="openSUSE Leap"\nVERSION="16.1"\nID="opensuse-leap"\n' > "${snap}/etc/os-release"
    printf 'set default=0\nset timeout=8\n' > "${snap}/boot/grub2/grub.cfg"
    { cat "$kernel"; printf 'WRONG SUBVOLUME: the kernel in a tree that is not the default subvolume\n'; } > "${root}/boot/vmlinuz"
    : > "${work}/${name}decoyinitrd/WRONG-SUBVOLUME"
    (cd "${work}/${name}decoyinitrd" && echo WRONG-SUBVOLUME | cpio -o -H newc --quiet | gzip -1) > "${root}/boot/initrd-${ver}"
    ln "${root}/boot/vmlinuz" "${root}/@/boot/vmlinuz"
    ln "${root}/boot/initrd-${ver}" "${root}/@/boot/initrd-${ver}"
    sha_good=$(sha256sum < "$kernel" | cut -d' ' -f1)
    sha_bad=$(sha256sum < "${root}/boot/vmlinuz" | cut -d' ' -f1)

    part="${work}/${name}part.img" disk="${work}/${name}.img"
    truncate -s 256M "$part"
    "$mkfs" -q -f -r "$root" -L lbvol -U 9b8ad28f-40ea-4210-875e-efb8d094771e \
        --subvol rw:@ --subvol rw:@/boot/grub2/x86_64-efi --subvol rw:@/boot/grub2/i386-pc --subvol rw:@/var \
        --subvol rw:@/usr/local --subvol rw:@/srv --subvol rw:@/root --subvol rw:@/opt --subvol rw:@/home \
        --subvol rw:@/.snapshots --subvol default:@/.snapshots/1/snapshot "$part" >/dev/null
    rm -rf "$root"

    esp=$(new_esp "${name}esp")
    policy "$esp" 'version = 1\n'
    mmd -i "$esp" ::/EFI/opensuse ::/loader ::/loader/entries
    printf 'shim stand-in\n' > "${work}/${name}.shim"
    mcopy -i "$esp" "${work}/${name}.shim" ::/EFI/opensuse/shim.efi
    mcopy -i "$esp" "${work}/${name}.shim" ::/EFI/opensuse/grub.efi
    # SC2016: $root is GRUB's variable, written as is.
    # shellcheck disable=SC2016
    printf 'set btrfs_relative_path="yes"\nsearch --fs-uuid --set=root 9b8ad28f-40ea-4210-875e-efb8d094771e\nset prefix=($root)/boot/grub2\nconfigfile ($root)/boot/grub2/grub.cfg\n' > "${work}/${name}.cfg"
    mcopy -i "$esp" "${work}/${name}.cfg" ::/EFI/opensuse/grub.cfg
    printf 'title openSUSE Leap 16.1\nversion %s\nlinux /boot/vmlinuz\ninitrd /boot/initrd-%s\noptions root=UUID=9b8ad28f-40ea-4210-875e-efb8d094771e console=%s lbsnapper panic=0\n' \
        "$ver" "$ver" "$console" > "${work}/${name}.conf"
    mcopy -i "$esp" "${work}/${name}.conf" ::/loader/entries/leap.conf

    size=$((($(stat -c %s "$part") + 1048575) / 1048576))
    dd if=/dev/zero of="$disk" bs=1M count=0 seek=$((size + 110)) status=none
    sgdisk -n 1:2048:+96M -t 1:ef00 -n 2:0:+"${size}"M -t 2:8300 "$disk" >/dev/null
    dd if="$esp" of="$disk" bs=512 seek=2048 conv=notrunc status=none
    dd if="$part" of="$disk" bs=512 seek=$((2048 + 96 * 2048)) conv=notrunc,sparse status=none
    rm -f "$part"
    boot "$name" "${volume_wait:-$wait_secs}" 'Run /init as init process'
    mcopy -n -i "${disk}@@1048576" ::/loader/boot-trust.log "${work}/${name}.trust" 2>/dev/null || : > "${work}/${name}.trust"
    shown=$(grep -a -o '"sha256":"[0-9a-f]*"' "${work}/${name}.trust" | sort -u | tr '\n' ' ')
    if has "$name" 'Mounted native btrfs volume' && has "$name" "ommand line: .*lbsnapper" \
        && has "$name" 'Run /init as init process' && ! has "$name" "Skipping .* partition" \
        && grep -a -q "\"event\":\"image_loaded_native\".*\"sha256\":\"${sha_good}\"" "${work}/${name}.trust" \
        && ! grep -a -q "${sha_bad}" "${work}/${name}.trust"; then
        ok "${scenario}: the default subvolume's kernel started through two symlinks, and the top-level decoy didn't"
    else
        echo "digests the trust log shows: ${shown}(real ${sha_good}, decoy ${sha_bad})" >&2
        fail "${scenario}: expected the kernel and initrd from the default subvolume (the snapper snapshot), not the decoy" "$name"
    fi
    rm -f "$disk"
}
if want btrfs-boot-snapper; then btrfs_snapper_boot; fi

# --- btrfs-boot-at, btrfs-boot-at-inside, btrfs-boot-rootfs ---------------------
# How Ubuntu, Mint, Debian and Calamares lay a btrfs root out: a subvolume `@`
# (Debian: `@rootfs`) holds the system with /boot inside it, `@home` sits beside
# it, and the default subvolume stays the top level (ID 5). The entry is the one
# lamboot-install writes there: `linux /boot/vmlinuz-<version>`, a path inside
# the subvolume, with `rootflags=subvol=@` naming it.
#   btrfs-boot-at         the entry is on the ESP
#   btrfs-boot-at-inside  the entry is in @/boot/loader/entries
#   btrfs-boot-rootfs     the same as btrfs-boot-at-inside with @rootfs
#   btrfs-boot-subvolid   the entry names its root by subvolid=, and another
#                         kernel sits at the same path in the top level
# btrfs_at_boot SCENARIO SUBVOLUME esp|inside subvol|subvolid [decoy]
btrfs_at_boot() {
    local scenario="$1" sub="$2" where="$3" by="$4" decoy="${5:-}" name="${1//-/}" ver=6.8.0-51-generic
    local uuid=5f0c1a52-9d1e-4f6b-8a3d-2b7c9e410a77 mid=0123456789abcdef0123456789abcdef
    local root="${work}/${1//-/}root" part="${work}/${1//-/}part.img" disk="${work}/${1//-/}.img"
    local mkfs="${MKFS_BTRFS_SUBVOL:-mkfs.btrfs}" mkfs_help esp size sha_good sha_bad="" rootflags id
    if ! command -v sgdisk >/dev/null 2>&1 || ! command -v "$mkfs" >/dev/null 2>&1 || ! command -v cpio >/dev/null 2>&1; then
        skip "${scenario} (sgdisk, mkfs.btrfs or cpio not installed)"
        return
    fi
    mkfs_help=$("$mkfs" --help 2>&1 || true)
    if [[ $mkfs_help != *--subvol* ]]; then
        skip "${scenario} (${mkfs} has no --subvol; btrfs-progs 6.12 or newer is needed, and MKFS_BTRFS_SUBVOL can name one)"
        return
    fi
    mkdir -p "${root}/${sub}/boot" "${root}/${sub}/etc" "${root}/${sub}/home" "${root}/@home/user" "${work}/${name}initrd"
    cp "$kernel" "${root}/${sub}/boot/vmlinuz-${ver}"
    : > "${work}/${name}initrd/init"
    (cd "${work}/${name}initrd" && echo init | cpio -o -H newc --quiet | gzip -1) > "${root}/${sub}/boot/initrd.img-${ver}"
    printf 'ID=ubuntu\n' > "${root}/${sub}/etc/os-release"
    sha_good=$(sha256sum < "$kernel" | cut -d' ' -f1)
    if [ -n "$decoy" ]; then
        mkdir -p "${root}/boot"
        { cat "$kernel"; printf 'WRONG SUBVOLUME\n'; } > "${root}/boot/vmlinuz-${ver}"
        cp "${root}/${sub}/boot/initrd.img-${ver}" "${root}/boot/initrd.img-${ver}"
        sha_bad=$(sha256sum < "${root}/boot/vmlinuz-${ver}" | cut -d' ' -f1)
    fi

    esp=$(new_esp "${name}esp")
    policy "$esp" 'version = 1\n'
    truncate -s 256M "$part"
    "$mkfs" -q -f -r "$root" -L lbvol -U "$uuid" --subvol "rw:${sub}" --subvol rw:@home "$part" >/dev/null
    rootflags="rootflags=subvol=${sub}"
    if [ "$by" = subvolid ]; then
        # mkfs numbers the subvolumes in an order of its own, so ask the image.
        id=$(btrfs inspect-internal dump-tree -t root "$part" \
            | awk -v want="$sub" '/ ROOT_BACKREF | ROOT_REF /{ if (match($0, /ROOT_REF [0-9]+\)/)) { split(substr($0, RSTART, RLENGTH - 1), f, " "); id = f[2] } else id = "" } id != "" && $0 ~ (" name " want "$") { print id; exit }')
        [ -n "$id" ] || { fail "${scenario}: the image gives no ID for ${sub}" "$name"; return; }
        rootflags="rootflags=subvolid=${id}"
    fi
    printf '# Written by lamboot-install\ntitle      Ubuntu 24.04 (%s)\nversion    %s\nmachine-id %s\nsort-key   %s\nlinux      /boot/vmlinuz-%s\ninitrd     /boot/initrd.img-%s\noptions    root=UUID=%s rw %s console=%s lbat panic=0\n' \
        "$ver" "$ver" "$mid" "$mid" "$ver" "$ver" "$uuid" "$rootflags" "$console" > "${work}/${name}.conf"
    if [ "$where" = esp ]; then
        mmd -i "$esp" ::/loader ::/loader/entries
        mcopy -i "$esp" "${work}/${name}.conf" "::/loader/entries/${mid}-${ver}.conf"
    else
        mkdir -p "${root}/${sub}/boot/loader/entries"
        cp "${work}/${name}.conf" "${root}/${sub}/boot/loader/entries/${mid}-${ver}.conf"
        "$mkfs" -q -f -r "$root" -L lbvol -U "$uuid" --subvol "rw:${sub}" --subvol rw:@home "$part" >/dev/null
    fi
    rm -rf "$root"

    size=$((($(stat -c %s "$part") + 1048575) / 1048576))
    dd if=/dev/zero of="$disk" bs=1M count=0 seek=$((size + 110)) status=none
    sgdisk -n 1:2048:+96M -t 1:ef00 -n 2:0:+"${size}"M -t 2:8300 "$disk" >/dev/null
    dd if="$esp" of="$disk" bs=512 seek=2048 conv=notrunc status=none
    dd if="$part" of="$disk" bs=512 seek=$((2048 + 96 * 2048)) conv=notrunc,sparse status=none
    rm -f "$part"
    boot "$name" "${volume_wait:-$wait_secs}" 'Run /init as init process'
    mcopy -n -i "${disk}@@1048576" ::/loader/boot-trust.log "${work}/${name}.trust" 2>/dev/null || : > "${work}/${name}.trust"
    if has "$name" "ommand line: .*${rootflags} .*lbat" && has "$name" 'Run /init as init process' \
        && grep -a -q "\"event\":\"image_loaded_native\".*\"sha256\":\"${sha_good}\"" "${work}/${name}.trust" \
        && { [ -z "$sha_bad" ] || ! grep -a -q "$sha_bad" "${work}/${name}.trust"; }; then
        ok "${scenario}: the kernel and initrd in ${sub} started"
    else
        grep -a -E '"event":"(preflight_issue|bls_entries_found|volume_mounted|entries_discovered)"' "${work}/${name}.trust" | cut -c1-260 >&2 || true
        fail "${scenario}: expected the kernel and initrd in ${sub} to start" "$name"
    fi
    rm -f "$disk"
}
if want btrfs-boot-at;        then btrfs_at_boot btrfs-boot-at @ esp subvol; fi
if want btrfs-boot-at-inside; then btrfs_at_boot btrfs-boot-at-inside @ inside subvol; fi
if want btrfs-boot-rootfs;    then btrfs_at_boot btrfs-boot-rootfs @rootfs inside subvol; fi
if want btrfs-boot-subvolid;  then btrfs_at_boot btrfs-boot-subvolid @ esp subvolid decoy; fi

# --- lvm-boot, lvm-boot-two-areas ----------------------------------------------
# The entry, kernel and initrd live on an ext4 logical volume of an LVM2
# physical volume that fills a second partition. The partition carries the Linux
# LVM type, as an installer sets it. The PV is made by the LVM2 tools in a
# short-lived QEMU guest that has the image as a disk (lvm-guest.sh), so it needs
# no root and no loop device: a small `spare` LV first so `root` doesn't start at
# the beginning of the data area, and neither LV is ever activated. The ext4
# filesystem is built from a directory in a file, then written over the LV's
# extents at the offset the tools report. LamBoot looks for a few conventional LV
# names, and `root` is one of them.
#   lvm-boot            one metadata area
#   lvm-boot-two-areas  two areas, the first rolled back to before `root` was
#                       made, so only the second (newer) one names the LV
#   lvm-boot-named      the LV is named `slash`, which LamBoot opens only because
#                       the entry on the ESP names it with root=/dev/mapper
#   lvm-boot-ubuntu-lv  the LV is named `ubuntu-lv`, the fourth name LamBoot tries,
#                       so the three before it fail with `reason=no_such_lv` in
#                       the trust log and the fourth mounts
lvm_initramfs="${work}/lvm-guest.cpio.gz"
lvm_kernel="${LVM_GUEST_KERNEL:-/boot/vmlinuz-$(uname -r)}"
lvm_modules="${LVM_GUEST_MODULES:-/lib/modules/$(uname -r)}"
# lvm_in_guest PV: run the shell commands on stdin in a guest that has PV as /dev/vda.
lvm_in_guest() {
    cat > "${work}/lvm-commands"
    [ -s "$lvm_initramfs" ] || "${script_dir}/lvm-guest.sh" --initramfs "$lvm_modules" "$lvm_initramfs" 2>>"${work}/lvm.log" || return 1
    "${script_dir}/lvm-guest.sh" "$lvm_kernel" "$lvm_initramfs" "$1" "${work}/lvm-commands" 2>>"${work}/lvm.log"
}
# The first metadata area of PV takes the bytes OLD (a copy of the same image made earlier) has there.
lvm_roll_back_first_area() {
    python3 -I - "$1" "$2" <<'PY'
import struct, sys
cur, old = sys.argv[1:3]
with open(cur, 'rb') as f:
    f.seek(512)
    label = f.read(512)
    header = label[struct.unpack_from('<I', label, 20)[0]:]
    pos = 40
    while header[pos:pos + 16] != bytes(16):
        pos += 16
    pos += 16
    first = struct.unpack_from('<QQ', header, pos)
    second_start = struct.unpack_from('<QQ', header, pos + 16)[0]
with open(old, 'rb') as f:
    f.seek(first[0])
    stale = f.read(first[1])
with open(cur, 'r+b') as f:
    f.seek(first[0])
    f.write(stale)
    f.seek(first[0])
    first_text = f.read(first[1])
    f.seek(second_start)
    second_text = f.read(first[1])
if b'root {' in first_text or b'root {' not in second_text:
    sys.exit('the first area still names root, or the second one does not')
PY
}

# lvm_pv_image PV SIZE_MIB COPIES LV_MIB TREE [LV_NAME]
lvm_pv_image() {
    local pv="$1" size="$2" copies="$3" lv_mib="$4" tree="$5" lv="${6:-root}" lvfile="${work}/lvmroot.ext4" pe_start extent range first
    local mda="" answers
    [ "$copies" -eq 1 ] || mda="--metadatasize 256k"
    truncate -s "${size}M" "$pv"
    lvm_in_guest "$pv" >/dev/null <<EOF || return 1
lvm pvcreate -q -y --pvmetadatacopies $copies $mda /dev/vda
lvm vgcreate -q lamvg /dev/vda
lvm lvcreate -q -y -an --zero n -n spare -L 4M lamvg
EOF
    [ "$copies" -eq 1 ] || cp --sparse=always "$pv" "${pv}.stage1"
    answers=$(lvm_in_guest "$pv" <<EOF
lvm lvcreate -q -y -an --zero n -n $lv -L ${lv_mib}M lamvg
pe_start=\$(lvm pvs --noheadings --units b --nosuffix -o pe_start /dev/vda | tr -d ' ')
extent=\$(lvm vgs --noheadings --units b --nosuffix -o vg_extent_size lamvg | tr -d ' ')
range=\$(lvm lvs --noheadings -o seg_pe_ranges lamvg/$lv | tr -d ' ')
echo "LBLVM pe_start=\$pe_start"
echo "LBLVM extent=\$extent"
echo "LBLVM range=\$range"
EOF
    ) || return 1
    pe_start=$(sed -n 's/^pe_start=//p' <<<"$answers")
    extent=$(sed -n 's/^extent=//p' <<<"$answers")
    range=$(sed -n 's/^range=//p' <<<"$answers")
    [ -n "$pe_start" ] && [ -n "$extent" ] && [ -n "$range" ] || return 1
    range="${range##*:}"
    first="${range%-*}"
    [ "$copies" -eq 1 ] || lvm_roll_back_first_area "$pv" "${pv}.stage1" || return 1
    truncate -s "${lv_mib}M" "$lvfile"
    mkfs.ext4 -q -F -L lbvol -d "$tree" "$lvfile" || return 1
    dd if="$lvfile" of="$pv" bs=1M seek=$(((pe_start + first * extent) / 1048576)) conv=notrunc status=none
    rm -f "$lvfile" "${pv}.stage1"
}

# lvm_boot SCENARIO COPIES [LV_NAME]: With on_md set, the volume group is on one
# half of a software RAID mirror.
lvm_boot() {
    local scenario="$1" copies="$2" lv="${3:-root}" name tree part disk esp size lv_mib bytes tool
    name="${scenario//-/}"
    for tool in sgdisk lvm busybox depmod modprobe mkfs.ext4 cpio; do
        command -v "$tool" >/dev/null 2>&1 || { skip "${scenario} (${tool} not installed)"; return; }
    done
    [ -r "$lvm_kernel" ] && [ -d "$lvm_modules" ] \
        || { skip "${scenario} (no kernel and modules for the LVM guest at ${lvm_kernel} and ${lvm_modules}; set LVM_GUEST_KERNEL and LVM_GUEST_MODULES)"; return; }
    esp=$(new_esp "${name}esp")
    policy "$esp" 'version = 1\n'
    tree="${work}/${name}tree" part="${work}/${name}part.img" disk="${work}/${name}.img"
    mkdir -p "${tree}/loader/entries" "${work}/${name}initrd"
    cp "$kernel" "${tree}/vmlinuz"
    : > "${work}/${name}initrd/init"
    (cd "${work}/${name}initrd" && echo init | cpio -o -H newc --quiet | gzip -1) > "${tree}/initrd.img"
    printf 'title LVM entry\nversion 1\nlinux /vmlinuz\ninitrd /initrd.img\noptions console=%s lblvm panic=0\n' "$console" > "${tree}/loader/entries/a.conf"
    if [ "$lv" = slash ]; then
        # A name LamBoot doesn't try by itself, so the entry is on the ESP and
        # names the volume, as an installed system's does.
        sed "s/lblvm/lblvm root=\/dev\/mapper\/lamvg-slash/" "${tree}/loader/entries/a.conf" > "${work}/${name}.conf"
        rm -rf "${tree}/loader"
        mmd -i "$esp" ::/loader ::/loader/entries
        mcopy -i "$esp" "${work}/${name}.conf" ::/loader/entries/a.conf
    fi
    bytes=$(($(stat -c %s "$kernel") + $(stat -c %s "${tree}/initrd.img")))
    lv_mib=$((((bytes / 1048576 + 9) + 3) / 4 * 4))
    size=$(((lv_mib + 16 + 3) / 4 * 4))
    [ "$size" -ge 64 ] || size=64
    if ! lvm_pv_image "$part" "$size" "$copies" "$lv_mib" "$tree" "$lv"; then
        tail -n 5 "${work}/lvm.log" >&2 2>/dev/null || true
        fail "${scenario}: couldn't build the physical volume" "$name"
        rm -rf "$part" "${part}.stage1"
        return
    fi
    if [ -n "${on_md:-}" ]; then
        python3 -I "${script_dir}/md-member.py" "${part}.md" "$part" 1.2 5 0
        mv "${part}.md" "$part"
        size=$((size + 1))
    fi
    dd if=/dev/zero of="$disk" bs=1M count=0 seek=$((size + 110)) status=none
    sgdisk -n 1:2048:+96M -t 1:ef00 -n 2:0:+"${size}"M -t 2:8e00 "$disk" >/dev/null
    dd if="$esp" of="$disk" bs=512 seek=2048 conv=notrunc status=none
    dd if="$part" of="$disk" bs=512 seek=$((2048 + 96 * 2048)) conv=notrunc,sparse status=none
    rm -f "$part"
    boot "$name" "${volume_wait:-$wait_secs}" 'Run /init as init process'
    if has "$name" 'Mounted native LVM volume' && has "$name" "ommand line: console=${console} lblvm" \
        && has "$name" 'Run /init as init process' && ! has "$name" "Skipping .* partition"; then
        ok "${scenario}: the logical volume was mounted natively, and its entry's kernel started and unpacked its initrd"
    else fail "${scenario}: expected 'Mounted native LVM volume' and the kernel and initrd from the entry on that volume" "$name"; fi
    if [ "$lv" = ubuntu-lv ]; then
        # The serial console shows the event name but not its note; the note is in the
        # trust log on the ESP, the first partition of the disk (sector 2048).
        mcopy -n -i "${disk}@@1048576" ::/loader/boot-trust.log "${work}/${name}.trust" 2>/dev/null || : > "${work}/${name}.trust"
        absent=$(grep -a -c '"lvm_lv_open_failed".*error_token=unsupported reason=no_such_lv' "${work}/${name}.trust" || true)
        if [ "$absent" -eq 0 ] && grep -a -q '"volume_mounted"' "${work}/${name}.trust"; then
            ok "${scenario}: the names tried before ubuntu-lv, absent from the volume group, left no lvm_lv_open_failed event"
        else fail "${scenario}: expected no reason=no_such_lv event with a volume mounted, saw ${absent}" "$name"; fi
    fi
    rm -f "$disk"
}
if want lvm-boot;           then lvm_boot lvm-boot 1; fi
if want lvm-boot-two-areas; then lvm_boot lvm-boot-two-areas 2; fi
if want lvm-boot-ubuntu-lv; then lvm_boot lvm-boot-ubuntu-lv 1 ubuntu-lv; fi
if want lvm-boot-named;     then lvm_boot lvm-boot-named 1 slash; fi
if want lvm-boot-md;        then on_md=1 lvm_boot lvm-boot-md 1; fi

# --- zfs-boot, zfs-boot-label0, zfs-boot-mirror ----------------------------------
# Real OpenZFS 2.3.9 boot pools, not ones built here: no mkfs tool writes ZFS
# without root and the ZFS kernel module. The lamzfs real-pool batch (its p22
# pool) leaves three 640 MiB GPT disk images, each with a 64 MiB ESP and a
# partition holding `bpool` (compatibility=grub2, bootfs=BOOT/default) with a
# Debian kernel and initrd, /vmlinuz and /initrd.img as relative symlinks and
# the entries a.conf and b.conf. They're too large to keep in the repository, so
# LAMBOOT_ZFS_BOOT_IMAGES names the directory that holds them (the batch's out/p22,
# or a flat directory of the .zst files) and the scenarios skip without it.
#   zfs-boot         the pool as created
#   zfs-boot-label0  the first label of the pool's partition zeroed
#   zfs-boot-mirror  a two-disk mirror with only the first disk present
# Only the ESP changes: the loader goes in as the removable-media loader. The
# images carry an x86_64 kernel, so nothing here runs on aarch64.

# zfs_image STEM: the compressed disk of a p22 variant, if it's there.
zfs_image() {
    local stem="$1" dir="${LAMBOOT_ZFS_BOOT_IMAGES:-}" file
    [ -n "$dir" ] || return 1
    for file in "${dir}/${stem}.0.img.zst" "${dir}/${stem}/images/${stem}.0.img.zst"; do
        [ -r "$file" ] && { printf '%s\n' "$file"; return 0; }
    done
    return 1
}

# zfs_boot NAME STEM: boot the disk with the loader on its ESP twice. The
# default entry is b.conf, a kernel with no initrd, reached through the /vmlinuz
# symlink. Then default_entry picks a.conf, which adds the initrd behind the
# /initrd.img symlink; the kernel only reaches "Run /init" after it has unpacked
# those 55 MB. Both files can only have come from the pool.
zfs_boot() {
    local name="$1" stem="$2" src disk esp
    if [ "$arch" != x86_64 ]; then echo "n/a: ${name} (the images hold an x86_64 kernel)"; return; fi
    if ! command -v zstd >/dev/null 2>&1; then skip "${name} (zstd not installed)"; return; fi
    if ! src=$(zfs_image "$stem"); then
        skip "${name} (set LAMBOOT_ZFS_BOOT_IMAGES to the directory with ${stem}.0.img.zst)"
        return
    fi
    disk="${work}/${name}.img"
    zstd -d -q --sparse -o "$disk" "$src"
    # The ESP starts at sector 2048.
    esp="${disk}@@1048576"
    mmd -i "$esp" ::/EFI/LamBoot
    mcopy -o -i "$esp" "$efi" "::/EFI/BOOT/${boot_name}"
    policy "$esp" 'version = 1\n'
    boot "$name" "${volume_wait:-$wait_secs}" "ommand line: console=${console} lbzfsb"
    if has "$name" 'Mounted native ZFS volume' && has "$name" "ommand line: console=${console} lbzfsb" \
        && ! has "$name" "Skipping ZFS"; then
        ok "${name}: the pool was imported natively and the kernel from its entry started"
    else fail "${name}: expected 'Mounted native ZFS volume' and the kernel from b.conf on that pool" "$name"; fi
    # lamzfs was handed exactly one member; the mirror's second disk isn't attached.
    mcopy -n -i "$esp" ::/loader/boot-trust.log "${work}/${name}.trust" 2>/dev/null || : > "${work}/${name}.trust"
    if grep -a -q '"event":"volume_mounted".*backend=lamzfs@[0-9.]* pool_guid=[0-9a-fx]* members=1 ' "${work}/${name}.trust"; then
        ok "${name}: the trust log names the lamzfs volume with one pool member"
    else fail "${name}: expected volume_mounted with backend=lamzfs and members=1 in the trust log" "$name"; fi
    policy "$esp" 'version = 1\ndefault_entry = "bls-a"\n'
    boot_image="$disk" boot "${name}-initrd" "${volume_wait:-$wait_secs}" 'Run /init as init process'
    if has "${name}-initrd" "ommand line: console=${console} lbzfs " && has "${name}-initrd" 'Run /init as init process'; then
        ok "${name}: the kernel from a.conf unpacked the initrd read through the symlink"
    else fail "${name}: expected a.conf's kernel to unpack its initrd and run /init" "${name}-initrd"; fi
    rm -f "$disk"
}
if want zfs-boot;        then zfs_boot zfs-boot        real_p22_bootable; fi
if want zfs-boot-label0; then zfs_boot zfs-boot-label0 real_p22_label0zeroed; fi
if want zfs-boot-mirror; then zfs_boot zfs-boot-mirror real_p22_mirror; fi

# --- default-entry ------------------------------------------------------------
# Which entry boots on its own: default_pattern first, then default_entry, and
# otherwise the newest kernel (below; with one version, the first listed). Three entries, each with its own marker on
# the command line.
if want default-entry; then
    img=$(new_esp defentry)
    entry "$img" a.conf "Entry A" "console=${console} lba panic=0"
    entry "$img" b.conf "Entry B" "console=${console} lbb panic=0"
    entry "$img" c.conf "Entry C" "console=${console} lbc panic=0"
    policy "$img" 'version = 1\ndefault_entry = "bls-b"\n'
    boot defentry "$wait_secs" "ommand line: console=${console} lb[abc]"
    if has defentry "ommand line: console=${console} lbb"; then ok "default-entry: default_entry names the entry that boots"
    else fail "default-entry: expected the entry named by default_entry (bls-b) to boot" defentry; fi
    policy "$img" 'version = 1\ndefault_entry = "bls-b"\ndefault_pattern = "bls-c*"\n'
    boot_image="$img" boot defentry2 "$wait_secs" "ommand line: console=${console} lb[abc]"
    if has defentry2 "ommand line: console=${console} lbc"; then ok "default-entry: default_pattern outranks default_entry"
    else fail "default-entry: expected default_pattern bls-c* to beat default_entry bls-b" defentry2; fi
    printf 'timeout 0\ndefault c.conf\n' > "${work}/loader.conf"
    mcopy -o -i "$img" "${work}/loader.conf" ::/loader/loader.conf
    policy "$img" 'version = 1\n'
    boot_image="$img" boot defentry3 "$wait_secs" "ommand line: console=${console} lb[abc]"
    if has defentry3 "ommand line: console=${console} lbc"; then ok "default-entry: with nothing chosen in LamBoot, loader.conf's default starts"
    else fail "default-entry: expected loader.conf's c.conf to boot" defentry3; fi
fi

# --- newest-kernel ------------------------------------------------------------
# A clone that got a new machine ID: the old kernel's entry keeps the ID it was
# cloned with, which lists it first.
if want newest-kernel; then
    img=$(new_esp newest)
    entry "$img" old.conf "Old kernel" unused
    for spec in "old 5555 6.1.0" "new aaaa 6.2.0"; do
        read -r name mid version <<<"$spec"
        printf 'title %s kernel\nsort-key linux\nmachine-id %s\nversion %s\nlinux /vmlinuz\noptions root=/dev/vda2 console=%s lb%s panic=0\n' \
            "$name" "$mid" "$version" "$console" "$name" > "${work}/newest.conf"
        mcopy -o -i "$img" "${work}/newest.conf" "::/loader/entries/${name}.conf"
    done
    policy "$img" 'version = 1\n'
    boot newest "$wait_secs" "ommand line: .*lb\(old\|new\)"
    if has newest "ommand line: .*lbnew"; then ok "newest-kernel: the newer kernel starts, not the first listed"
    else fail "newest-kernel: expected the 6.2.0 entry to boot" newest; fi
    policy "$img" 'version = 1\ndefault_entry = "bls-old"\n'
    boot_image="$img" boot newest2 "$wait_secs" "ommand line: .*lb\(old\|new\)"
    if has newest2 "ommand line: .*lbold"; then ok "newest-kernel: a default_entry still wins"
    else fail "newest-kernel: expected default_entry bls-old to boot" newest2; fi
fi

# --- fallback-order -----------------------------------------------------------
# After the default entry fails, fallback_order names what starts next, ahead
# of the first entry in menu order.
if want fallback-order; then
    img=$(new_esp fallback)
    entry "$img" z-bad.conf "Bad entry" "console=${console} lbbad ${refuse}"
    entry "$img" a-first.conf "First entry" "console=${console} lbfirst panic=0"
    entry "$img" m-chosen.conf "Chosen entry" "console=${console} lbchosen panic=0"
    policy "$img" 'version = 1\ndefault_entry = "bls-z-bad"\n[security]\nfallback_order = ["bls-m-chosen"]\n'
    boot fallback "$wait_secs" "ommand line: console=${console} lb[cf]"
    if has fallback "'Bad entry' failed to start" && has fallback "ommand line: console=${console} lbchosen" \
        && ! has fallback "ommand line: console=${console} lbfirst"; then
        ok "fallback-order: the entry named in fallback_order started after the default failed"
    else fail "fallback-order: expected m-chosen, not a-first, after z-bad failed" fallback; fi
fi

# --- boot-counting ------------------------------------------------------------
# A BLS entry named with +N has N tries left. Booting it on the FAT ESP renames
# the file to one with N-1 left and one more done (a+3 becomes a+2-1, as in the
# UAPI.1 boot counting section), which is what systemd-bless-boot and the
# installer's success unit read; an entry out of tries (+0-M) is never picked
# on its own and its file keeps its name.
if want boot-counting; then
    img=$(new_esp counting)
    entry "$img" a+3.conf "Counted entry" "console=${console} lbcount panic=0"
    entry "$img" b+0-2.conf "Exhausted entry" "console=${console} lbspent panic=0"
    policy "$img" 'version = 1\n'
    boot counting "$wait_secs" "ommand line: console=${console} lb[cs]"
    if mdir -b -i "$img" ::/loader/entries 2>/dev/null | grep -Eq '/a\+2-1\.conf$' \
        && ! mdir -b -i "$img" ::/loader/entries 2>/dev/null | grep -Eq '/a\+(3|2)\.conf$' \
        && mdir -b -i "$img" ::/loader/entries 2>/dev/null | grep -Eq '/b\+0-2\.conf$' \
        && has counting "ommand line: console=${console} lbcount" && ! has counting "ommand line: console=${console} lbspent"; then
        ok "boot-counting: a+3 became a+2-1 on the ESP, and the exhausted entry wasn't picked or renamed"
    else
        mdir -b -i "$img" ::/loader/entries >&2 || true
        fail "boot-counting: expected a+2-1.conf (and no a+2.conf) on the ESP, b+0-2.conf untouched, and only the counted entry started" counting
    fi
fi

# --- uki-boot-counting --------------------------------------------------------
# A UKI named with +N is counted by its file name, as a BLS entry is: booting
# it takes a try off the name (a+3.efi becomes a+2-1.efi) before the image is
# started, on both routes the image can take (LamBoot's native loader and the
# firmware's LoadImage), and an exhausted UKI (+0-M) isn't picked over a healthy
# one. Needs systemd's ukify and EFI stub; UKIFY and UKI_STUB name them when
# they aren't in the distribution's places.
if want uki-boot-counting; then
    ukify="${UKIFY:-$(command -v ukify || echo /usr/lib/systemd/ukify)}"
    uki_stub="${UKI_STUB:-/usr/lib/systemd/boot/efi/linux${efi_suffix}.efi.stub}"
    if [ ! -r "$uki_stub" ] || [ ! -r "$ukify" ]; then
        skip "uki-boot-counting needs systemd's ukify and the $uki_stub EFI stub"
    else
        printf 'PRETTY_NAME="CI Linux"\nID=ci\n' > "${work}/uki-osrel"
        uki_build() {
            python3 "$ukify" build --linux "$kernel" --stub "$uki_stub" --cmdline "console=${console} $1 panic=0" \
                --os-release "@${work}/uki-osrel" --output "$2" >/dev/null 2>&1
        }
        if uki_build lbukicount "${work}/ukicount.efi" && uki_build lbukispent "${work}/ukispent.efi"; then
            for route in always never; do
                img=$(new_esp "ukicount-${route}")
                mmd -i "$img" ::/EFI/Linux
                mcopy -i "$img" "${work}/ukicount.efi" "::/EFI/Linux/a+3.efi"
                mcopy -i "$img" "${work}/ukispent.efi" "::/EFI/Linux/b+0-2.efi"
                policy "$img" "version = 1\n[loader]\nnative_pe = \"${route}\"\n"
                boot "ukicount-${route}" "$wait_secs" "ommand line: console=${console} lbuki[cs]"
                names=$(mdir -b -i "$img" ::/EFI/Linux 2>/dev/null || true)
                if printf '%s\n' "$names" | grep -Eq '/a\+2-1\.efi$' && ! printf '%s\n' "$names" | grep -Eq '/a\+(3|2)\.efi$' \
                    && printf '%s\n' "$names" | grep -Eq '/b\+0-2\.efi$' \
                    && has "ukicount-${route}" "ommand line: console=${console} lbukicount" && ! has "ukicount-${route}" "ommand line: console=${console} lbukispent"; then
                    ok "uki-boot-counting (${route}): a+3.efi became a+2-1.efi, and the exhausted UKI wasn't picked or renamed"
                else
                    printf '%s\n' "$names" >&2
                    fail "uki-boot-counting (${route}): expected a+2-1.efi (and no a+3.efi or a+2.efi), b+0-2.efi untouched, and only the counted UKI started" "ukicount-${route}"
                fi
            done
            boot_image="${work}/ukicount-always.img" boot ukicount-again "$wait_secs" "ommand line: console=${console} lbuki[cs]"
            if mdir -b -i "${work}/ukicount-always.img" ::/EFI/Linux 2>/dev/null | grep -Eq '/a\+1-2\.efi$'; then
                ok "uki-boot-counting: a second boot took the next try (a+2-1.efi became a+1-2.efi)"
            else fail "uki-boot-counting: expected a+1-2.efi after a second boot" ukicount-again; fi
        else
            fail "uki-boot-counting: ukify couldn't build the test UKIs" ukicount-always
        fi
    fi
fi

# --- firmware-route -----------------------------------------------------------
# native_pe = "never" hands the kernel to the firmware's LoadImage instead of
# LamBoot's own loader, and the trust log says which one did the work.
if want firmware-route; then
    img=$(new_esp fwroute)
    entry "$img" a.conf "Entry" "console=${console} lbfw panic=0"
    policy "$img" 'version = 1\n[loader]\nnative_pe = "never"\n'
    boot fwroute "$wait_secs" "ommand line: console=${console} lbfw"
    mcopy -n -i "$img" ::/loader/boot-trust.log "${work}/fwroute.trust" 2>/dev/null || : > "${work}/fwroute.trust"
    if has fwroute "ommand line: console=${console} lbfw" && grep -q '"event":"image_loaded_firmware"' "${work}/fwroute.trust" \
        && ! grep -q '"event":"image_loaded_native"' "${work}/fwroute.trust"; then
        ok "firmware-route: native_pe = never loaded the kernel through the firmware"
    else fail "firmware-route: expected image_loaded_firmware and no image_loaded_native" fwroute; fi
fi

# --- discovery-kinds ----------------------------------------------------------
# Entries that aren't BLS files: Windows, GRUB, rEFInd, a unified kernel image
# with its own name and a diagnostic module. LamBoot's own binary stands in for
# each of them; discovery only needs the file to exist. Then a denylist hides
# two of them.
if want discovery-kinds; then
    img=$(new_esp kinds)
    mmd -i "$img" ::/EFI/Microsoft ::/EFI/Microsoft/Boot ::/EFI/grub ::/EFI/refind ::/EFI/Linux ::/EFI/LamBoot/modules
    mcopy -i "$img" "$efi" ::/EFI/Microsoft/Boot/bootmgfw.efi
    mcopy -i "$img" "$efi" "::/EFI/grub/grub${efi_suffix}.efi"
    mcopy -i "$img" "$efi" "::/EFI/refind/refind_${efi_suffix}.efi"
    mcopy -i "$img" "$efi" ::/EFI/LamBoot/modules/pci-inventory.efi
    uki_ok=0
    if command -v llvm-objcopy >/dev/null 2>&1; then
        printf 'PRETTY_NAME="CI Linux"\nID=ci\n' > "${work}/osrel"
        printf 'console=%s lbuki' "$console" > "${work}/cmdline"
        printf '9.9.9-ci' > "${work}/uname"
        llvm-objcopy --add-section .osrel="${work}/osrel" --add-section .cmdline="${work}/cmdline" \
            --add-section .uname="${work}/uname" "$efi" "${work}/uki.efi" && uki_ok=1
        mcopy -i "$img" "${work}/uki.efi" ::/EFI/Linux/ci.efi
    fi
    policy "$img" 'version = 1\ndefault_timeout_ms = 0\n'
    boot kinds "$wait_secs" 'Found .* boot entries'
    missing=""
    for want_line in 'Found Windows Boot Manager' 'Found GRUB Bootloader' 'Found rEFInd Boot Manager' 'Found diagnostic module'; do
        has kinds "$want_line" || missing="${missing} [${want_line}]"
    done
    if [ "$uki_ok" = 1 ]; then has kinds 'Found Linux UKI: .* -> CI Linux (9.9.9-ci)' || missing="${missing} [UKI named from .osrel and .uname]"; fi
    # Booted from the removable path, LamBoot must not offer itself as "EFI Fallback".
    has kinds 'EFI Fallback synthetic' || missing="${missing} [self-loop guard]"
    if [ -z "$missing" ]; then ok "discovery-kinds: Windows, GRUB, rEFInd, the UKI and the module were each found, and no self-looping fallback"
    else fail "discovery-kinds: not found:${missing}" kinds; fi
    policy "$img" 'version = 1\ndefault_timeout_ms = 0\n[security]\ndenylist = ["*bootmgfw*", "*grub*"]\n'
    boot_image="$img" boot kinds2 "$wait_secs" 'Found .* boot entries'
    if has kinds2 'Found rEFInd Boot Manager' && ! has kinds2 'Found Windows Boot Manager' && ! has kinds2 'Found GRUB Bootloader'; then
        ok "discovery-kinds: the denylist hid Windows and GRUB and left rEFInd"
    else fail "discovery-kinds: expected only rEFInd to survive the denylist" kinds2; fi
fi

# --- menu-keys ----------------------------------------------------------------
# Keys typed at the menu, sent through the QEMU monitor as a keyboard would
# send them. With no timeout the menu waits; Down then Enter picks the second
# entry. With a timeout, any key stops the countdown (Esc here), so nothing boots on its own.
press_keys() {
    python3 -I -c 'import socket, sys, time
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
time.sleep(0.5)
for key in sys.argv[2:]:
    s.sendall(("sendkey " + key + "\n").encode())
    time.sleep(1)
s.close()' "${work}/monitor.sock" "$@"
}
menu_pick_second() {
    press_keys down ret
    local waited=0
    while [ "$waited" -lt $((20 * slow)) ] && ! has "$1" "ommand line: console=${console} lb[abc]"; do sleep 1; waited=$((waited + 1)); done
}
menu_escape() {
    press_keys esc
    sleep $((10 * slow))
}
# aarch64's virt machine has no keyboard until a USB one is added, and the monitor's sendkey needs one.
if want menu-keys && [ "$arch" != x86_64 ]; then echo "n/a: menu-keys (x86_64 only; the virt machine has no keyboard)"; fi
if want menu-keys && [ "$arch" = x86_64 ]; then
    img=$(new_esp keys)
    entry "$img" a.conf "Entry A" "console=${console} lba panic=0"
    entry "$img" b.conf "Entry B" "console=${console} lbb panic=0"
    policy "$img" 'version = 1\ndefault_timeout_ms = 0\n'
    boot_monitor="unix:${work}/monitor.sock,server,nowait" boot_during=menu_pick_second \
        boot keys $((wait_secs + 20 * slow)) 'Found 2 boot entries'
    # Which of the two sorts first isn't the point; the second one listed must be the one that boots.
    second=$(tr -d '\r' < "${work}/keys.serial" | grep -a -m1 -E '^   1\) ' | cut -c7- || true)
    if [ -n "$second" ] && has keys "Booting: ${second}"; then
        ok "menu-keys: Down then Enter at a held menu booted the second entry listed"
    else fail "menu-keys: expected Down then Enter to boot the second entry listed ('${second}')" keys; fi
    policy "$img" 'version = 1\ndefault_timeout_ms = 8000\n'
    boot_image="$img" boot_monitor="unix:${work}/monitor.sock,server,nowait" boot_during=menu_escape \
        boot keys2 $((wait_secs + 20 * slow)) 'Found 2 boot entries'
    if has keys2 'Found 2 boot entries' && ! has keys2 'ommand line: console='; then
        ok "menu-keys: Esc stopped the countdown, so nothing booted on its own"
    else fail "menu-keys: expected no boot after Esc during an 8 s countdown" keys2; fi
fi

# --- the command line editor and the default key -------------------------------
# Keys typed into the serial console, as a terminal sends them. Each argument is
# one key or a run of characters, with \r, \x08 and \x1b escapes; "wait=N" sleeps,
# and "for=TEXT" waits until the console has said TEXT since the last for=.
serial_keys() {
    python3 -I -c 'import codecs, select, socket, sys, time
s = socket.socket(socket.AF_UNIX)
s.connect(sys.argv[1])
seen = b""
def drain(seconds, text=None):
    global seen
    end = time.time() + seconds
    while time.time() < end and not (text and text in seen):
        if select.select([s], [], [], 0.05)[0]:
            data = s.recv(65536)
            seen += data
            if not data:
                # The machine is gone; let the time pass all the same.
                time.sleep(max(0, end - time.time()))
for arg in sys.argv[2:]:
    if arg.startswith("for="):
        drain(120, arg[4:].encode())
        drain(0.5)
        seen = b""
        continue
    if arg.startswith("wait="):
        drain(float(arg[5:]))
        continue
    data = codecs.decode(arg, "unicode_escape").encode("latin-1")
    for chunk in [data] if data[:1] == b"\x1b" else [bytes([b]) for b in data]:
        s.sendall(chunk)
        drain(0.15)
    # The terminal driver holds a lone Escape until it knows no sequence follows.
    drain(3 if data == b"\x1b" else 0.5)
s.close()' "${work}/serial.sock" "$@"
}
# The text menu's keys, then time for the kernel to say what it was given.
serial_session() {
    serial_keys "${keys[@]}"
    local waited=0
    while [ -n "$until_line" ] && [ "$waited" -lt $((20 * slow)) ] && ! has "$1" "$until_line"; do sleep 1; waited=$((waited + 1)); done
}
keys=() until_line=""
# boot_keys NAME IMAGE LINE KEY...: boot the image, type the keys once the menu
# is up, and wait for LINE.
boot_keys() {
    local name="$1" img="$2"
    until_line="$3"
    shift 3
    keys=("$@")
    boot_image="$img" boot_serial="${work}/serial.sock" boot_during=serial_session \
        boot "$name" $((wait_secs + 20 * slow)) 'd: Make default\|d: Remove the stored'
}
# on_esp IMAGE PATH: print a file from the ESP, or nothing.
on_esp() { mcopy -n -i "$1" "::$2" "${work}/on_esp" >/dev/null 2>&1 && cat "${work}/on_esp"; rm -f "${work}/on_esp"; }

# --- snapshot-timeshift, snapshot-snapper, snapshot-outside --------------------
# The "Snapshots" submenu on a real btrfs. Keys go to the text menu over serial;
# snapshot-timeshift-gui sends them to the graphical menu.
#   snapshot-timeshift  Ubuntu's @ layout with Timeshift: an old snapshot with
#                       another kernel starts from its own files, one without a
#                       kernel isn't offered, and the default stays the system
#   snapshot-snapper    openSUSE Leap's layout with Snapper: the running snapshot
#                       isn't listed, an older one starts
#   snapshot-outside    /boot is a partition of its own: Nothing is offered
snapshot_uuid=3c0d7e91-4b7a-4d55-9a6f-1f2e3d4c5b6a

snapshot_tools() {
    local mkfs="${MKFS_BTRFS_SUBVOL:-mkfs.btrfs}" mkfs_help
    if ! command -v sgdisk >/dev/null 2>&1 || ! command -v "$mkfs" >/dev/null 2>&1 || ! command -v cpio >/dev/null 2>&1; then
        skip "$1 (sgdisk, mkfs.btrfs or cpio not installed)"
        return 1
    fi
    mkfs_help=$("$mkfs" --help 2>&1 || true)
    [[ $mkfs_help == *--subvol* ]] || { skip "$1 (${mkfs} has no --subvol; btrfs-progs 6.12 or newer is needed, and MKFS_BTRFS_SUBVOL can name one)"; return 1; }
}

# snapshot_initrd OUT EXTRA_KIB: an initrd whose size tells it apart in the
# kernel's "Freeing initrd memory".
snapshot_initrd() {
    local dir="${work}/snapinitrd"
    rm -rf "${dir:?}" && mkdir -p "$dir"
    : > "${dir}/init"
    head -c "$(($2 * 1024))" /dev/urandom > "${dir}/filler"
    (cd "$dir" && printf 'init\nfiller\n' | cpio -o -H newc --quiet | gzip -1) > "$1"
}

# snapshot_tree TREE VERSION INITRD_KIB TAG: /boot and /etc of one system. The
# kernel is the test kernel with TAG after it, so each has its own digest.
snapshot_tree() {
    mkdir -p "$1/boot" "$1/etc"
    { cat "$kernel"; printf '%s\n' "$4"; } > "$1/boot/vmlinuz-$2"
    snapshot_initrd "$1/boot/initrd.img-$2" "$3"
    printf 'ID=ubuntu\n' > "$1/etc/os-release"
    printf 'UUID=%s / btrfs subvol=@ 0 1\n' "$snapshot_uuid" > "$1/etc/fstab"
}

timeshift_info() {
    printf '{\n  "created" : "1700000000",\n  "tags" : "D",\n  "comments" : "%s",\n  "type" : "btrfs"\n}\n' "$2" > "$1/info.json"
}

# snapshot_disk NAME ROOT ESP SUBVOL...: a disk with the ESP and a btrfs made
# from ROOT.
snapshot_disk() {
    local name="$1" root="$2" esp="$3" part="${work}/$1part.img" disk="${work}/$1.img" size arg subvols=()
    shift 3
    for arg in "$@"; do subvols+=(--subvol "$arg"); done
    truncate -s 256M "$part"
    "${MKFS_BTRFS_SUBVOL:-mkfs.btrfs}" -q -f -r "$root" -L lbvol -U "$snapshot_uuid" "${subvols[@]}" "$part" >/dev/null
    rm -rf "${root:?}"
    size=$((($(stat -c %s "$part") + 1048575) / 1048576))
    dd if=/dev/zero of="$disk" bs=1M count=0 seek=$((size + 110)) status=none
    sgdisk -n 1:2048:+96M -t 1:ef00 -n 2:0:+"${size}"M -t 2:8300 "$disk" >/dev/null
    dd if="$esp" of="$disk" bs=512 seek=2048 conv=notrunc status=none
    dd if="$part" of="$disk" bs=512 seek=$((2048 + 96 * 2048)) conv=notrunc,sparse status=none
    rm -f "$part"
}

# The initrd size the kernel reports, in KiB.
initrd_kib() { tr -d '\r' < "${work}/$1.serial" | grep -a -o 'Freeing initrd memory: [0-9]*K' | grep -o '[0-9]*' | head -1; }
snapshot_trust() { mcopy -n -i "${work}/$1.img@@1048576" ::/loader/boot-trust.log "${work}/$2.trust" 2>/dev/null || : > "${work}/$2.trust"; }

snapshot_timeshift() {
    local scenario=snapshot-timeshift name=snapts run=6.8.0-51-generic old=6.5.0-9-generic
    local root="${work}/snaptsroot" esp missing sha_old
    snapshot_tools "$scenario" || return 0
    local snaps="${root}/timeshift-btrfs/snapshots"
    snapshot_tree "${root}/@" "$run" 16 RUNNING
    mkdir -p "${root}/@home"
    snapshot_tree "${snaps}/2026-01-02_03-04-00/@" "$old" 3072 OLD
    timeshift_info "${snaps}/2026-01-02_03-04-00" "before the upgrade"
    mkdir -p "${snaps}/2026-02-02_03-04-00/@/etc" "${snaps}/2026-02-02_03-04-00/@/boot"
    printf 'ID=ubuntu\n' > "${snaps}/2026-02-02_03-04-00/@/etc/os-release"
    timeshift_info "${snaps}/2026-02-02_03-04-00" "no kernel here"
    sha_old=$(sha256sum < "${snaps}/2026-01-02_03-04-00/@/boot/vmlinuz-${old}" | cut -d' ' -f1)

    esp=$(new_esp "${name}esp")
    policy "$esp" 'version = 1\ndefault_timeout_ms = 8000\n'
    mmd -i "$esp" ::/loader ::/loader/entries
    printf 'title Ubuntu\nversion %s\nlinux /boot/vmlinuz-%s\ninitrd /boot/initrd.img-%s\noptions root=UUID=%s rw rootflags=subvol=@ resume=UUID=dead console=%s lbsnap panic=0\n' \
        "$run" "$run" "$run" "$snapshot_uuid" "$console" > "${work}/${name}.conf"
    mcopy -i "$esp" "${work}/${name}.conf" ::/loader/entries/ubuntu.conf
    snapshot_disk "$name" "$root" "$esp" rw:@ rw:@home \
        rw:timeshift-btrfs/snapshots/2026-01-02_03-04-00/@ rw:timeshift-btrfs/snapshots/2026-02-02_03-04-00/@
    cp "${work}/${name}.img" "${work}/${name}-default.img"

    # s opens the submenu, d is refused, Escape goes back, s again, Enter.
    boot_keys "$name" "${work}/${name}.img" 'Run /init as init process' s 'for=before the upgrade' d "for=can't be the default" '\x1b' 'wait=2' s 'for=before the upgrade' '\r'
    snapshot_trust "$name" "$name"
    missing=""
    has "$name" 's) Snapshots' || missing="${missing} [the Snapshots line]"
    has "$name" "2026-01-02 03:04  Timeshift: before the upgrade  \[${old}\]" || missing="${missing} [the row]"
    has "$name" 'no kernel here' && missing="${missing} [a snapshot whose kernel is gone was listed]"
    has "$name" '1 more can.t start' || missing="${missing} [the reason for the other]"
    has "$name" "A snapshot can't be the default." || missing="${missing} [d refused]"
    has "$name" "ommand line: root=UUID=${snapshot_uuid} rw console=${console} lbsnap panic=0 rootflags=subvol=timeshift-btrfs/snapshots/2026-01-02_03-04-00/@ noresume" \
        || missing="${missing} [the command line]"
    [ "$(initrd_kib "$name")" -ge 3000 ] 2>/dev/null || missing="${missing} [the snapshot's initrd]"
    grep -a -q "\"event\":\"image_loaded_native\".*\"sha256\":\"${sha_old}\"" "${work}/${name}.trust" || missing="${missing} [the snapshot's kernel]"
    grep -a -q '"event":"snapshot_boot"' "${work}/${name}.trust" || missing="${missing} [snapshot_boot]"
    grep -a -q '"event":"bli_default_set"' "${work}/${name}.trust" && missing="${missing} [a default was stored]"
    if [ -z "$missing" ]; then ok "${scenario}: the old snapshot started from its own kernel and initrd, and the one without a kernel wasn't offered"
    else grep -a -E '"event":"(snapshots?_|preflight_issue)' "${work}/${name}.trust" | cut -c1-260 >&2 || true; fail "${scenario}: missing:${missing}" "$name"; fi

    # The same variable store again: @saved must not mean the snapshot.
    printf 'version = 1\ndefault_timeout_ms = 2000\ndefault_entry = "@saved"\n' > "${work}/${name}.policy"
    mcopy -o -i "${work}/${name}.img@@1048576" "${work}/${name}.policy" ::/EFI/LamBoot/policy.toml
    boot_vars="${work}/${name}.vars" boot_image="${work}/${name}.img" boot "${name}again" "$wait_secs" 'Run /init as init process'
    if has "${name}again" 'ommand line: .*rootflags=subvol=@ .*lbsnap' && ! has "${name}again" 'timeshift-btrfs'; then
        ok "${scenario}: the next start is the running system"
    else fail "${scenario}: expected the running system on the next start" "${name}again"; fi

    if [ "$arch" = x86_64 ]; then
        snap_gui_keys() {
            press_keys s esc s ret
            local waited=0
            while [ "$waited" -lt $((20 * slow)) ] && ! has "$1" 'Run /init as init process'; do sleep 1; waited=$((waited + 1)); done
        }
        boot_extra=(-device VGA)
        boot_monitor="unix:${work}/monitor.sock,server,nowait" boot_during=snap_gui_keys \
            boot_image="${work}/${name}-default.img" boot snapgui $((wait_secs + 40 * slow)) 'Found 1 boot entries'
        if has snapgui 'ommand line: .*rootflags=subvol=timeshift-btrfs/snapshots/2026-01-02_03-04-00/@ noresume'; then
            ok "snapshot-timeshift: the graphical submenu closed on Escape and started the snapshot on Enter"
        else fail "snapshot-timeshift: expected the snapshot from the graphical submenu" snapgui; fi
    fi
    rm -f "${work}/${name}.img" "${work}/${name}-default.img"
}
if want snapshot-timeshift; then snapshot_timeshift; fi

snapshot_snapper() {
    local scenario=snapshot-snapper name=snapsn run=6.12.0-160100.10-default old=6.12.0-160000.5-default
    local root="${work}/snapsnroot" esp missing sha_old n
    snapshot_tools "$scenario" || return 0
    local snaps="${root}/@/.snapshots"
    snapshot_tree "${snaps}/3/snapshot" "$run" 16 RUNNING
    snapshot_tree "${snaps}/2/snapshot" "$old" 3072 OLD
    # Leap's /boot names its files by two symlinks into /usr/lib/modules.
    mkdir -p "${snaps}/2/snapshot/usr/lib/modules/${old}"
    mv "${snaps}/2/snapshot/boot/vmlinuz-${old}" "${snaps}/2/snapshot/usr/lib/modules/${old}/vmlinuz"
    ln -s "../usr/lib/modules/${old}/vmlinuz" "${snaps}/2/snapshot/boot/vmlinuz-${old}"
    mv "${snaps}/2/snapshot/boot/initrd.img-${old}" "${snaps}/2/snapshot/boot/initrd-${old}"
    # A snapshot whose kernel went with its modules: The link in /boot is left.
    mkdir -p "${snaps}/1/snapshot/etc" "${snaps}/1/snapshot/boot"
    ln -s ../usr/lib/modules/6.12.0-1-default/vmlinuz "${snaps}/1/snapshot/boot/vmlinuz-6.12.0-1-default"
    printf 'initrd\n' > "${snaps}/1/snapshot/boot/initrd-6.12.0-1-default"
    for n in 1 2 3; do
        printf '<?xml version="1.0"?>\n<snapshot>\n  <type>single</type>\n  <num>%s</num>\n  <date>2026-03-0%s 05:06:07</date>\n  <description>number %s</description>\n</snapshot>\n' \
            "$n" "$n" "$n" > "${snaps}/${n}/info.xml"
    done
    sha_old=$(sha256sum < "${snaps}/2/snapshot/usr/lib/modules/${old}/vmlinuz" | cut -d' ' -f1)

    esp=$(new_esp "${name}esp")
    policy "$esp" 'version = 1\ndefault_timeout_ms = 8000\n'
    mmd -i "$esp" ::/loader ::/loader/entries
    printf 'title openSUSE Leap 16.1\nversion %s\nlinux /boot/vmlinuz-%s\ninitrd /boot/initrd.img-%s\noptions root=UUID=%s console=%s lbsnap panic=0\n' \
        "$run" "$run" "$run" "$snapshot_uuid" "$console" > "${work}/${name}.conf"
    mcopy -i "$esp" "${work}/${name}.conf" ::/loader/entries/leap.conf
    snapshot_disk "$name" "$root" "$esp" rw:@ rw:@/.snapshots rw:@/.snapshots/1/snapshot \
        rw:@/.snapshots/2/snapshot default:@/.snapshots/3/snapshot

    boot_keys "$name" "${work}/${name}.img" 'Run /init as init process' s 'for=Snapper 2: number 2' '\r'
    snapshot_trust "$name" "$name"
    missing=""
    has "$name" "2026-03-02 05:06 UTC  Snapper 2: number 2  \[${old}\]" || missing="${missing} [the row]"
    has "$name" 'Snapper 3' && missing="${missing} [the running snapshot was listed]"
    has "$name" 'Snapper 1' && missing="${missing} [a snapshot whose kernel is gone was listed]"
    has "$name" 'usually read-only' || missing="${missing} [the read-only note]"
    has "$name" "ommand line: root=UUID=${snapshot_uuid} console=${console} lbsnap panic=0 rootflags=subvol=@/.snapshots/2/snapshot noresume" \
        || missing="${missing} [the command line]"
    [ "$(initrd_kib "$name")" -ge 3000 ] 2>/dev/null || missing="${missing} [the snapshot's initrd]"
    grep -a -q "\"event\":\"image_loaded_native\".*\"sha256\":\"${sha_old}\"" "${work}/${name}.trust" || missing="${missing} [the snapshot's kernel]"
    if [ -z "$missing" ]; then ok "${scenario}: snapshot 2 started through its symlinks, with the running one and the empty one left out"
    else grep -a -E '"event":"(snapshots?_|preflight_issue)' "${work}/${name}.trust" | cut -c1-260 >&2 || true; fail "${scenario}: missing:${missing}" "$name"; fi

    # Nothing but the timeout: the running system, and no snapshot was read.
    boot_image="${work}/${name}.img" boot "${name}again" "$wait_secs" 'Run /init as init process'
    if has "${name}again" "ommand line: root=UUID=${snapshot_uuid} console=${console} lbsnap panic=0" \
        && ! has "${name}again" 'noresume'; then
        ok "${scenario}: the default is the running system"
    else fail "${scenario}: expected the running system by default" "${name}again"; fi
    rm -f "${work}/${name}.img"
}
if want snapshot-snapper; then snapshot_snapper; fi

snapshot_outside() {
    local scenario=snapshot-outside name=snapout run=6.8.0-51-generic root="${work}/snapoutroot" esp
    snapshot_tools "$scenario" || return 0
    local snap="${root}/timeshift-btrfs/snapshots/2026-01-02_03-04-00"
    snapshot_tree "${root}/@" "$run" 16 RUNNING
    # A kernel left under the mount point, which the snapshot captured.
    snapshot_tree "${snap}/@" 6.5.0-9-generic 16 STALE
    printf 'UUID=1111 /boot ext4 defaults 0 2\n' >> "${snap}/@/etc/fstab"
    timeshift_info "$snap" "stale boot"

    esp=$(new_esp "${name}esp")
    policy "$esp" 'version = 1\ndefault_timeout_ms = 8000\n'
    mmd -i "$esp" ::/loader ::/loader/entries
    printf 'title Ubuntu\nversion %s\nlinux /boot/vmlinuz-%s\ninitrd /boot/initrd.img-%s\noptions root=UUID=%s rw rootflags=subvol=@ console=%s lbsnap panic=0\n' \
        "$run" "$run" "$run" "$snapshot_uuid" "$console" > "${work}/${name}.conf"
    mcopy -i "$esp" "${work}/${name}.conf" ::/loader/entries/ubuntu.conf
    snapshot_disk "$name" "$root" "$esp" rw:@ rw:timeshift-btrfs/snapshots/2026-01-02_03-04-00/@

    boot_keys "$name" "${work}/${name}.img" '' s 'wait=5' '\r' 'wait=2' '\x1b' 'wait=2'
    snapshot_trust "$name" "$name"
    if has "$name" '/boot is a partition or subvolume of its own' && ! has "$name" 'Linux version' \
        && [ "$(grep -a -c '"event":"snapshots_unavailable".*boot_outside_snapshot=1' "${work}/${name}.trust")" = 1 ]; then
        ok "${scenario}: nothing was offered, and the menu and the trust log say why"
    else grep -a '"event":"snapshot' "${work}/${name}.trust" | cut -c1-260 >&2 || true; fail "${scenario}: expected no snapshot and the reason" "$name"; fi
    rm -f "${work}/${name}.img"
}
if want snapshot-outside; then snapshot_outside; fi

if want editor-text; then
    img=$(new_esp edtext)
    mmd -i "$img" ::/EFI/LamBoot/reports
    # Longer than the 80 columns of the console, so the editor has to scroll.
    line="console=${console} lbtext panic=0 pad=$(printf 'x%.0s' {1..90}) end"
    entry "$img" a.conf "Entry" "$line"
    policy "$img" 'version = 1\ndefault_timeout_ms = 8000\n'
    boot_keys edesc "$img" "" e 'zz' 'wait=10' '\x1b' 'wait=10'
    if has edesc 'Edit kernel command line' && ! has edesc 'ommand line: console=' \
        && [ -z "$(on_esp "$img" /EFI/LamBoot/reports/boot.json)" ]; then
        ok "editor-text: e stopped the 8 s countdown, and Escape went back without starting anything"
    else fail "editor-text: expected the editor to open, stop the countdown and close on Escape" edesc; fi
    # Home, Delete and the c again, End, both kinds of Backspace and both word
    # jumps, as an xterm sends them.
    boot_keys edgo "$img" "ommand line: console=${console} lbtext" \
        e '\x1b[H' '\x1b[3~' 'c' '\x1b[F' ' tail_aa' '\x08' '\x7f' 'b' '\x1b[A' 'mid_' '\x1b[1;5D' 'pre ' '\r'
    edited="${line} pre mid_tail_b"
    missing=""
    has edgo "ommand line: ${edited}\s*$" || missing="${missing} [the kernel's command line]"
    on_esp "$img" /EFI/LamBoot/reports/boot.json > "${work}/edgo.json"
    grep -qF "\"cmdline\": \"${edited}\"" "${work}/edgo.json" || missing="${missing} [boot.json cmdline]"
    grep -q '"cmdline_edited": true' "${work}/edgo.json" || missing="${missing} [boot.json cmdline_edited]"
    on_esp "$img" /loader/boot-trust.log > "${work}/edgo.trust"
    grep -a '"event":"cmdline_edited"' "${work}/edgo.trust" | grep -qF "cmdline=${edited}" || missing="${missing} [trust log]"
    if [ -z "$missing" ]; then ok "editor-text: the line edited over serial reached the kernel, boot.json and the trust log"
    else fail "editor-text: missing:${missing}" edgo; fi
    policy "$img" 'version = 1\ndefault_timeout_ms = 2000\n'
    boot_image="$img" boot edagain "$wait_secs" "ommand line: console=${console} lbtext"
    if has edagain "ommand line: ${line}\s*$" && on_esp "$img" /EFI/LamBoot/reports/boot.json | grep -q '"cmdline_edited": false'; then
        ok "editor-text: the next start has the entry's own line"
    else fail "editor-text: expected the entry's own line on the next start" edagain; fi
    # The stub refuses this line and hands back. The menu must hold, and the
    # entry, which was never tried as it is, must not be given up on. The arm64
    # kernel's stub carries on without the initrd, so nothing fails there.
    if [ "$arch" != x86_64 ]; then echo "n/a: editor-text, the line that fails (the arm64 stub starts without a missing initrd)"
    else
    policy "$img" 'version = 1\ndefault_timeout_ms = 0\n[security]\ncrash_threshold = 10\n'
    boot_keys edfail "$img" "failed to start" e ' initrd=\\nope.img' '\r' 'wait=8'
    if has edfail "'Entry' failed to start" && ! has edfail "ommand line: ${line}\s*$"; then
        ok "editor-text: an edited line that doesn't start leaves the menu waiting, with nothing else started"
    else fail "editor-text: expected the menu to hold after the edited line failed" edfail; fi
    fi
fi

if want editor-gui; then
    if [ "$arch" != x86_64 ]; then echo "n/a: editor-gui (x86_64 only; the virt machine has no keyboard)"
    else
        img=$(new_esp edgui)
        mmd -i "$img" ::/EFI/LamBoot/reports
        entry "$img" a.conf "Entry" "console=${console} lbgui panic=0"
        policy "$img" 'version = 1\ndefault_timeout_ms = 30000\n'
        gui_keys() {
            # x and Escape first: that change must be gone when e opens again.
            press_keys e x esc e spc l b minus n e w left left left backspace delete i n ret
            local waited=0
            while [ "$waited" -lt $((20 * slow)) ] && ! has "$1" "ommand line: console=${console}"; do sleep 1; waited=$((waited + 1)); done
        }
        boot_extra=(-device VGA)
        boot_monitor="unix:${work}/monitor.sock,server,nowait" boot_during=gui_keys \
            boot_image="$img" boot edgui $((wait_secs + 40 * slow)) 'Found 1 boot entries'
        # "lb-new", three left, Backspace and Delete take "-n", "in" goes there.
        if has edgui "ommand line: console=${console} lbgui panic=0 lbinew\s*$" \
            && on_esp "$img" /EFI/LamBoot/reports/boot.json | grep -q '"cmdline_edited": true'; then
            ok "editor-gui: Escape dropped a change, and the line edited at the graphical menu reached the kernel"
        else fail "editor-gui: expected 'console=${console} lbgui panic=0 lbinew' from the graphical editor" edgui; fi
    fi
fi

if want editor-tpm; then
    if [ ! -r "$tpm_code" ] || ! command -v swtpm >/dev/null 2>&1 || ! command -v swtpm_setup >/dev/null 2>&1; then
        skip "editor-tpm (swtpm or TPM-capable firmware not installed)"
    else
        mkdir -p "${work}/edtpm-state"
        swtpm_setup --tpm2 --tpmstate "${work}/edtpm-state" --createek --overwrite --config /dev/null >/dev/null 2>&1
        swtpm socket --tpm2 --tpmstate dir="${work}/edtpm-state" \
            --ctrl type=unixio,path="${work}/edtpm-state/ctrl.sock" \
            --log file="${work}/edtpm-state/swtpm.log",level=20 \
            --pid file="${work}/edtpm-state/swtpm.pid" --daemon
        img=$(new_esp edtpm)
        entry "$img" a.conf "Entry" "console=${console} lbedtpm panic=0"
        policy "$img" 'version = 1\ndefault_timeout_ms = 0\n'
        boot_code="$tpm_code"
        boot_extra=(-chardev "socket,id=chrtpm,path=${work}/edtpm-state/ctrl.sock"
                    -tpmdev emulator,id=tpm0,chardev=chrtpm
                    -device "${tpm_device},tpmdev=tpm0")
        boot_keys edtpm "$img" "ommand line: console=${console} lbedtpm" e ' extra' '\r'
        if [ -r "${work}/edtpm-state/swtpm.pid" ]; then kill "$(cat "${work}/edtpm-state/swtpm.pid")" 2>/dev/null || true; fi
        python3 -I "$(dirname "${BASH_SOURCE[0]}")/swtpm-pcr-extends.py" "${work}/edtpm-state/swtpm.log" > "${work}/edtpm.extends" || true
        want12=$(python3 -I -c 'import hashlib,sys; c=(sys.argv[1] + "\0").encode("utf-16-le"); print(hashlib.sha256(bytes(32)+hashlib.sha256(c).digest()).hexdigest())' "console=${console} lbedtpm panic=0 extra")
        if [ "$(grep -c '^extend 12 ' "${work}/edtpm.extends")" = 1 ] && grep -q "^pcr 12 ${want12}$" "${work}/edtpm.extends"; then
            ok "editor-tpm: PCR 12 is the digest of the edited line, extended once"
        else fail "editor-tpm: PCR 12 isn't the single extend of the edited line's digest (${want12})" edtpm; fi
    fi
fi

if want editor-off; then
    img=$(new_esp edoff)
    entry "$img" a.conf "Entry" "console=${console} lboff panic=0"
    policy "$img" 'version = 1\ndefault_timeout_ms = 0\n[menu]\neditor = "off"\n'
    boot_keys edoff "$img" "ommand line: console=${console} lboff" e 'zz' '\r'
    if has edoff 'Editing is off (policy.toml' && ! has edoff 'e: Edit command line' \
        && has edoff "ommand line: console=${console} lboff panic=0\s*$"; then
        ok "editor-off: no hint, a line saying why, and the entry starts unchanged"
    else fail "editor-off: expected no editor with [menu] editor = off" edoff; fi
fi

if want editor-uki; then
    ukify="${UKIFY:-$(command -v ukify || echo /usr/lib/systemd/ukify)}"
    uki_stub="${UKI_STUB:-/usr/lib/systemd/boot/efi/linux${efi_suffix}.efi.stub}"
    if [ ! -r "$uki_stub" ] || [ ! -r "$ukify" ]; then
        skip "editor-uki needs systemd's ukify and the $uki_stub EFI stub"
    else
        img=$(new_esp eduki)
        python3 "$ukify" build --linux "$kernel" --stub "$uki_stub" --cmdline "console=${console} lbuki panic=0" \
            --output "${work}/ed.efi" >/dev/null 2>&1
        mmd -i "$img" ::/EFI/Linux
        mcopy -i "$img" "${work}/ed.efi" ::/EFI/Linux/a.efi
        policy "$img" 'version = 1\ndefault_timeout_ms = 0\n'
        ! tpm_ready || { boot_code="$tpm_code"; tpm_start eduki; }
        boot_keys eduki "$img" "ommand line: console=${console} lbuki" e ' lbmore' '\r'
        ! tpm_ready || tpm_stop eduki
        if has eduki "ommand line: console=${console} lbuki panic=0 lbmore\s*$" \
            && on_esp "$img" /loader/boot-trust.log | grep -a -q '"event":"cmdline_edited"'; then
            ok "editor-uki: without Secure Boot the UKI's stub took the edited line"
        else fail "editor-uki: expected the UKI to start with the edited line" eduki; fi
        # A .conf entry that names the UKI: The editor opens on the entry's own
        # options, which stand in for the image's line.
        img=$(new_esp eduki2)
        mmd -i "$img" ::/loader ::/loader/entries ::/uki
        mcopy -i "$img" "${work}/ed.efi" ::/uki/a.efi
        printf 'title Named\nversion 1\nuki /uki/a.efi\noptions console=%s lbconf panic=0\n' "$console" > "${work}/edconf.conf"
        mcopy -i "$img" "${work}/edconf.conf" ::/loader/entries/a.conf
        policy "$img" 'version = 1\ndefault_timeout_ms = 0\n'
        ! tpm_ready || { boot_code="$tpm_code"; tpm_start eduki2; }
        boot_keys eduki2 "$img" "ommand line: console=${console} lbconf" e ' lbmore' '\r'
        ! tpm_ready || tpm_stop eduki2
        if has eduki2 "ommand line: console=${console} lbconf panic=0 lbmore\s*$"; then
            ok "editor-uki: a .conf entry's uki starts with its edited options"
        else fail "editor-uki: expected the .conf entry's options, edited" eduki2; fi
        # systemd-boot measures the options it passes, and the stub measures
        # them again. Its start of the same line is a .conf entry that has it.
        sdboot="${SYSTEMD_BOOT:-/usr/lib/systemd/boot/efi/systemd-boot${efi_suffix}.efi}"
        if tpm_ready && [ -r "$sdboot" ]; then
            for case in eduki:lbuki eduki2:lbconf; do
                name="${case%:*}" word="${case#*:}"
                img=$(new_esp "${name}sd")
                mcopy -o -i "$img" "$sdboot" "::/EFI/BOOT/${boot_name}"
                mmd -i "$img" ::/loader ::/loader/entries ::/uki
                mcopy -i "$img" "${work}/ed.efi" ::/uki/a.efi
                printf 'title Control\nefi /uki/a.efi\noptions console=%s %s panic=0 lbmore\n' "$console" "$word" > "${work}/edsd.conf"
                mcopy -i "$img" "${work}/edsd.conf" ::/loader/entries/a.conf
                boot_code="$tpm_code"
                tpm_start "${name}sd"
                boot "${name}sd" "$wait_secs" "ommand line: console=${console} ${word}"
                tpm_stop "${name}sd"
                if [ -n "$(extends "${name}sd" 12)" ] && same_extends "$name" "${name}sd" 11 12; then
                    ok "editor-uki (${name}): an edited line gives PCR 11 and 12 as systemd-boot does"
                else fail "editor-uki (${name}): PCR 11 or 12 differ from systemd-boot's" "$name"; fi
            done
        else
            skip "editor-uki PCR comparison (needs swtpm, TPM firmware and systemd-boot)"
        fi
    fi
fi

if want default-key; then
    # None of these boots gets as far as a system that reports success, so the
    # crash counter climbs; the threshold keeps recovery out of the way.
    img=$(new_esp defkey)
    entry "$img" a.conf "Entry A" "console=${console} lba panic=0"
    entry "$img" b.conf "Entry B" "console=${console} lbb panic=0"
    policy "$img" 'version = 1\ndefault_timeout_ms = 0\ndefault_entry = "bls-a"\n[security]\ncrash_threshold = 10\n'
    # The menu starts on A, which is listed second.
    boot_keys dset "$img" "Stored as the default" '\x1b[A' d
    policy "$img" 'version = 1\ndefault_timeout_ms = 2000\ndefault_entry = "bls-a"\n[security]\ncrash_threshold = 10\n'
    boot_vars="${work}/dset.vars" boot_image="$img" boot duse "$wait_secs" "ommand line: console=${console} lb"
    policy "$img" 'version = 1\ndefault_timeout_ms = 0\ndefault_entry = "bls-a"\n[security]\ncrash_threshold = 10\n'
    # The menu now starts on the stored entry, B.
    boot_vars="${work}/duse.vars" boot_keys dunset "$img" "Stored default removed" d
    policy "$img" 'version = 1\ndefault_timeout_ms = 2000\ndefault_entry = "bls-a"\n[security]\ncrash_threshold = 10\n'
    boot_vars="${work}/dunset.vars" boot_image="$img" boot dgone "$wait_secs" "ommand line: console=${console} lb"
    if has dset 'Stored as the default' && has duse "ommand line: console=${console} lbb" \
        && has dunset 'Stored default removed' && has dgone "ommand line: console=${console} lba"; then
        ok "default-key: d stored the entry for later starts, and d again handed the choice back to policy.toml"
    else
        for n in dset duse dunset dgone; do fail "default-key: see the four boots" "$n"; done
    fi
fi

# --- terminal keys and the watchdog --------------------------------------------
# A serial terminal's Delete, Insert, Page Up and F keys reach the menu as
# Escape and characters. None of them may start an entry: Delete ends in "3~".
if want serial-keys; then
    img=$(new_esp skeys)
    for n in 0 1 2 3; do entry "$img" "e$n.conf" "Entry $n" "console=${console} lbkey$n panic=0"; done
    policy "$img" 'version = 1\ndefault_timeout_ms = 8000\n'
    # Delete, Insert, Page Up, F5, F1 as xterm sends them, then a lone Escape.
    boot_keys skeys "$img" "" '\x1b[3~' 'wait=2' '\x1b[2~' 'wait=2' '\x1b[5~' 'wait=2' '\x1b[15~' 'wait=2' \
        '\x1bOP' 'wait=2' '\x1b' 'wait=12'
    if ! has skeys 'ommand line: console=' && ! has skeys 'Booting:\|Rebooting'; then
        ok "serial-keys: the sequences of Delete, Insert, Page Up and F keys started nothing and stopped the countdown"
    else fail "serial-keys: a terminal key's sequence started something" skeys; fi
    policy "$img" 'version = 1\ndefault_timeout_ms = 0\n'
    boot_keys skeys2 "$img" "ommand line: console=" '\x1b[3~' '\x1b' '\x1b[B' '\r'
    if has skeys2 'ommand line: console=' && ! has skeys2 'ommand line: console=.* lbkey3'; then
        ok "serial-keys: the menu still takes keys after a sequence and after a lone Escape"
    else fail "serial-keys: expected the menu to go on taking keys" skeys2; fi
fi

# The firmware watchdog resets a machine that hangs. It has to be off while a
# person is at the menu, and on again once an entry is being started. The
# policy's floor is 120 seconds, so this takes five minutes.
if want watchdog; then
    if [ "$arch" != x86_64 ]; then echo "n/a: watchdog (x86_64 only; the hanging image is x86 code)"
    else
        img=$(new_esp wdog)
        # A PE application that only loops, as a kernel stuck in its stub would.
        python3 -I - "${work}/hang.efi" <<'HANGEOF'
import struct, sys
code = b"\xeb\xfe".ljust(512, b"\x00")
dos = b"MZ".ljust(0x3c, b"\x00") + struct.pack("<I", 0x40)
coff = b"PE\0\0" + struct.pack("<HHIIIHH", 0x8664, 1, 0, 0, 0, 240, 0x0022)
opt = struct.pack("<HBBIIIIIQIIHHHHHHIIIIHHQQQQII", 0x20b, 0, 0, 512, 0, 0, 0x1000, 0x1000, 0x10000000,
                  0x1000, 0x200, 0, 0, 0, 0, 0, 0, 0, 0x2000, 0x200, 0, 10, 0x0100, 0x100000, 0x1000,
                  0x100000, 0x1000, 0, 16) + bytes(16 * 8)
section = b".text\0\0\0" + struct.pack("<IIIIIIHHI", 2, 0x1000, 512, 0x200, 0, 0, 0, 0, 0x60000020)
open(sys.argv[1], "wb").write((dos + coff + opt + section).ljust(512, b"\x00") + code)
HANGEOF
        mmd -i "$img" ::/loader ::/loader/entries
        mcopy -i "$img" "${work}/hang.efi" ::/hang.efi
        printf 'title Hangs\nversion 1\nlinux /hang.efi\noptions lbhang\n' > "${work}/hang.conf"
        mcopy -i "$img" "${work}/hang.conf" ::/loader/entries/a.conf
        policy "$img" 'version = 1\ndefault_entry = "bls-a"\ndefault_timeout_ms = 20000\n[watchdog]\ngrace_seconds = 120\n'
        wdog_idle=no wdog_reset=0
        watchdog_session() {
            # A key stops the countdown; then sit for longer than the watchdog.
            # A menu that's still there draws itself again for the next key.
            serial_keys '\x1b[B' '\x1b[A' 'wait=150'
            local before
            before=$(stat -c %s "${work}/$1.serial")
            serial_keys '\x1b[B' '\x1b[A' 2>/dev/null || return 0
            [ "$(stat -c %s "${work}/$1.serial")" -gt "$before" ] && wdog_idle=yes || return 0
            serial_keys '\r'
            local start=$SECONDS
            while kill -0 "$pid" 2>/dev/null && [ $((SECONDS - start)) -lt 180 ]; do sleep 2; done
            kill -0 "$pid" 2>/dev/null || wdog_reset=$((SECONDS - start))
        }
        boot_image="$img" boot_serial="${work}/serial.sock" boot_during=watchdog_session \
            boot wdog "$wait_secs" 'd: Make default'
        if [ "$wdog_idle" = yes ]; then ok "watchdog: after a key stopped the countdown the menu outlived the watchdog period"
        else fail "watchdog: the machine was reset while a person was at the menu" wdog; fi
        if [ "$wdog_reset" -ge 100 ]; then ok "watchdog: an entry that hangs once selected is reset (after ${wdog_reset} s)"
        else fail "watchdog: expected a reset about 120 s after selecting a hanging entry (got ${wdog_reset})" wdog; fi
    fi
fi

# --- host-state ---------------------------------------------------------------
# What a Proxmox host injects (SMBIOS strings, the fw_cfg config blob, a VM
# generation ID) and what LamBoot leaves behind: boot.json and boot.log on the
# ESP, and the NVRAM variables the OS side reads (systemd's boot loader
# interface, LamBoot's health variables, the Boot#### entry it adds for itself).
if want host-state; then
    if [ "$arch" != x86_64 ]; then
        echo "n/a: host-state (x86_64 only; fw_cfg and vmgenid are read through x86 I/O ports)"
    else
        img=$(new_esp hoststate)
        mmd -i "$img" ::/EFI/LamBoot/reports
        # The self-installed Boot#### entry is only made when the canonical binary is on the ESP.
        mcopy -i "$img" "$efi" ::/EFI/LamBoot/lambootx64.efi
        entry "$img" a.conf "Entry" "console=${console} lbhost panic=0"
        policy "$img" 'version = 1\n'
        printf '{"vmid":"4242","fleet_id":"ci-fleet","role":"web","hostname":"ci-node"}' > "${work}/fwcfg.json"
        boot_extra=(-smbios "type=11,value=lamboot.vmid=111,value=lamboot.fleet-id=smbios-fleet"
                    -fw_cfg "name=opt/lamboot/config,file=${work}/fwcfg.json"
                    -device vmgenid,guid=0f9c6f4e-3a39-4f6e-a3c4-1b5a5d1b7e11)
        # What 0.17.1 left behind: These two non-volatile.
        if command -v virt-fw-vars >/dev/null 2>&1; then
            preset_vars "${work}/hoststate.template" \
                "LoaderInfo ${loader_guid} 4f006c0064000000" "ShimRetainProtocol ${shim_guid} 01"
            boot_vars="${work}/hoststate.template"
        fi
        boot hoststate "$wait_secs" "ommand line: console=${console} lbhost"
        mcopy -n -i "$img" ::/EFI/LamBoot/reports/boot.json "${work}/hoststate.json" 2>/dev/null || : > "${work}/hoststate.json"
        mcopy -n -i "$img" ::/EFI/LamBoot/reports/boot.log "${work}/hoststate.log" 2>/dev/null || : > "${work}/hoststate.log"
        if has hoststate 'SMBIOS OEM strings: 2' && has hoststate 'fw_cfg config: ' \
            && grep -q '"vmid": "4242"' "${work}/hoststate.json" && grep -q '"fleet_id": "ci-fleet"' "${work}/hoststate.json" \
            && grep -q '"role": "web"' "${work}/hoststate.json"; then
            ok "host-state: the SMBIOS strings were read and the fw_cfg blob overrode them in boot.json"
        else fail "host-state: expected two OEM strings, an fw_cfg blob and vmid 4242, fleet ci-fleet, role web in boot.json" hoststate; fi
        # The CPUID signature names KVM only when KVM runs the guest.
        if [ "${#accel[@]}" -eq 0 ] || has hoststate 'Hypervisor: KVM'; then ok "host-state: the hypervisor signature was read"
        else fail "host-state: expected 'Hypervisor: KVM' under KVM" hoststate; fi
        if grep -q '"schema_version": 1' "${work}/hoststate.json" && [ -s "${work}/hoststate.log" ]; then
            ok "host-state: boot.json (schema 1) and boot.log were written to the ESP"
        else fail "host-state: expected boot.json with schema_version 1 and a non-empty boot.log" hoststate; fi
        if command -v virt-fw-vars >/dev/null 2>&1; then
            virt-fw-vars --input "${work}/hoststate.vars" --output-json "${work}/hoststate.vars.json" >/dev/null 2>&1 || : > "${work}/hoststate.vars.json"
            missing=""
            for var in LamBootState LamBootCrashCount LamBootVersion LamBootVmGenId BootOrder; do
                grep -q "\"name\": \"${var}\"" "${work}/hoststate.vars.json" || missing="${missing} ${var}"
            done
            python3 -I - "${work}/hoststate.vars.json" <<'PYEOF' || missing="${missing} Boot#### named LamBoot, listed in BootOrder"
import json, re, sys
variables = json.load(open(sys.argv[1]))["variables"]
by_name = {v["name"]: bytes.fromhex(v["data"]) for v in variables}
order = by_name.get("BootOrder", b"")
numbers = [int.from_bytes(order[i:i + 2], "little") for i in range(0, len(order) - 1, 2)]
for name, data in by_name.items():
    if re.fullmatch(r"Boot[0-9A-F]{4}", name) and data[6:].decode("utf-16le", "replace").split("\0")[0] == "LamBoot":
        sys.exit(0 if int(name[4:], 16) in numbers else 1)
sys.exit(1)
PYEOF
            if grep -q -e '"name": "LoaderInfo"' -e '"name": "ShimRetainProtocol"' "${work}/hoststate.vars.json"; then
                fail "host-state: LoaderInfo and ShimRetainProtocol are volatile, yet one is still in NVRAM" hoststate
            else ok "host-state: the non-volatile LoaderInfo and ShimRetainProtocol of an older version are gone"; fi
            if [ -z "$missing" ]; then ok "host-state: the health and Boot#### variables are in NVRAM"
            else fail "host-state: not in NVRAM:${missing}" hoststate; fi
        else
            skip "host-state NVRAM check (virt-fw-vars not installed)"
        fi
    fi
fi

# --- chainload-systemd-boot, chainload-grub -----------------------------------
# A loader started from LamBoot's menu finds its configuration and kernels
# through its loaded image's DeviceHandle and FilePath. Each passes only when
# that loader, not LamBoot, started the kernel: The command line is in a file
# only the started loader reads.
if want chainload-systemd-boot; then
    sdboot="${SYSTEMD_BOOT:-/usr/lib/systemd/boot/efi/systemd-boot${efi_suffix}.efi}"
    if [ -r "$sdboot" ] && command -v virt-fw-vars >/dev/null 2>&1; then
        img=$(new_esp sdboot)
        # systemd-boot takes the removable-media path, the menu's "EFI Fallback",
        # so LamBoot gets a firmware boot entry of its own.
        mcopy -i "$img" "$efi" "::/EFI/LamBoot/lamboot${efi_suffix}.efi"
        mcopy -o -i "$img" "$sdboot" "::/EFI/BOOT/${boot_name}"
        virt-fw-vars --input "$vars_template" --output "${work}/sdboot.template" \
            --append-boot-filepath "\\EFI\\LamBoot\\lamboot${efi_suffix}.efi" >/dev/null 2>&1
        entry "$img" a.conf "Entry" "console=${console} lbsdboot panic=0"
        printf 'default a.conf\ntimeout 0\n' > "${work}/loader.conf"
        mcopy -i "$img" "${work}/loader.conf" ::/loader/loader.conf
        policy "$img" 'version = 1\ndefault_entry = "fallback"\ndefault_timeout_ms = 1000\n'
        boot_vars="${work}/sdboot.template"
        boot sdboot $((wait_secs + 20 * slow)) "ommand line: .*console=${console} lbsdboot"
        # LamBoot lists the same entry and, if systemd-boot comes back with
        # an error, starts it itself. So the trust log must show no kernel
        # loaded by LamBoot.
        mcopy -n -i "$img" ::/loader/boot-trust.log "${work}/sdboot.trust" 2>/dev/null || : > "${work}/sdboot.trust"
        if has sdboot "ommand line: .*console=${console} lbsdboot" && ! has sdboot 'failed to start' \
            && grep -a -q '"image_chainloaded"' "${work}/sdboot.trust" \
            && ! grep -a -q '"image_verified"' "${work}/sdboot.trust"; then
            ok "chainload-systemd-boot: systemd-boot read its configuration and entry and started the kernel"
        else fail "chainload-systemd-boot: expected systemd-boot to start the entry on the volume it came from" sdboot; fi
    else
        skip "chainload-systemd-boot (no systemd-boot at ${sdboot}, or no virt-fw-vars)"
    fi
fi

if want chainload-grub; then
    if [ "$arch" != x86_64 ]; then
        echo "n/a: chainload-grub (x86_64 only; the GRUB image is built from this machine's modules)"
    elif command -v grub-mkimage >/dev/null 2>&1 && [ -d /usr/lib/grub/x86_64-efi ]; then
        img=$(new_esp grub)
        # As distributions build it: A prefix without a device, so grub.cfg is
        # looked for on the volume GRUB was loaded from.
        grub-mkimage -O x86_64-efi -p /EFI/grub -o "${work}/grubx64.efi" \
            part_gpt fat normal linux echo serial terminal
        mmd -i "$img" ::/EFI/grub
        mcopy -i "$img" "${work}/grubx64.efi" ::/EFI/grub/grubx64.efi
        mcopy -i "$img" "$kernel" ::/vmlinuz
        printf 'echo "lbgrubcfg prefix=$prefix"\nlinux /vmlinuz console=%s lbgrub panic=0\nboot\n' "$console" \
            > "${work}/grub.cfg"
        mcopy -i "$img" "${work}/grub.cfg" ::/EFI/grub/grub.cfg
        policy "$img" 'version = 1\ndefault_entry = "grub"\ndefault_timeout_ms = 1000\n'
        boot grub $((wait_secs + 20 * slow)) "ommand line: .*console=${console} lbgrub "
        if has grub 'lbgrubcfg prefix=(hd0[^)]*)/EFI/grub' && has grub "ommand line: .*console=${console} lbgrub "; then
            ok "chainload-grub: GRUB read its grub.cfg from its own volume and started the kernel"
        else fail "chainload-grub: expected GRUB to read grub.cfg beside itself and start the kernel" grub; fi
    else
        skip "chainload-grub (grub-mkimage or the x86_64-efi modules not installed)"
    fi
fi

# --- windows-bootnext ---------------------------------------------------------
# Windows is started by the firmware: LamBoot names Windows' own boot entry in
# BootNext and restarts. A GRUB image that prints a line and halts stands in for
# Windows Boot Manager, on a disk with a GPT, because the entry is matched by
# partition. QEMU ends at the restart, so a second start over the same variables
# shows what the firmware does with the request.
if want windows-bootnext; then
    if [ "$arch" != x86_64 ]; then
        echo "n/a: windows-bootnext (x86_64 only; the stand-in is built from this machine's GRUB modules)"
    elif command -v grub-mkimage >/dev/null 2>&1 && [ -d /usr/lib/grub/x86_64-efi ] \
        && command -v sgdisk >/dev/null 2>&1 && command -v virt-fw-vars >/dev/null 2>&1; then
        global_guid=8be4df61-93ca-11d2-aa0d-00e098032b8c
        part_guid=5f1d2c3b-4a59-4687-90ab-cdef01234567
        img=$(new_esp winesp) disk="${work}/win.img"
        printf 'echo "lbwindows started"\nsleep 3\nhalt\n' > "${work}/win.cfg"
        grub-mkimage -O x86_64-efi -p /none -c "${work}/win.cfg" -o "${work}/bootmgfw.efi" echo sleep halt
        mmd -i "$img" ::/EFI/Microsoft ::/EFI/Microsoft/Boot
        mcopy -i "$img" "${work}/bootmgfw.efi" ::/EFI/Microsoft/Boot/bootmgfw.efi
        policy "$img" 'version = 1\ndefault_entry = "windows"\ndefault_timeout_ms = 1000\n[loader]\nwindows_start = "bootnext"\n'
        dd if=/dev/zero of="$disk" bs=1M count=0 seek=110 status=none
        sgdisk -n 1:2048:+96M -t 1:ef00 -u "1:${part_guid}" "$disk" >/dev/null
        dd if="$img" of="$disk" bs=512 seek=2048 conv=notrunc status=none
        win_trust() { mcopy -n -i "$1@@1048576" ::/loader/boot-trust.log "${work}/win.trust" 2>/dev/null || : > "${work}/win.trust"; }
        # win_var STORE NAME: the variable's data in hex, or "-".
        win_var() {
            virt-fw-vars --input "$1" --output-json "${work}/win.json" >/dev/null 2>&1 || return 0
            python3 -I -c 'import json, sys
print(next((v["data"] for v in json.load(open(sys.argv[1]))["variables"] if v["name"] == sys.argv[2]), "-"))' "${work}/win.json" "$2"
        }
        option=$(python3 -I -c '
import struct, sys, uuid
disk = struct.pack("<BBHIQQ", 4, 1, 42, 1, 2048, 96 * 2048) + uuid.UUID(sys.argv[1]).bytes_le + bytes([2, 2])
name = (chr(92).join(["", "EFI", "Microsoft", "Boot", "bootmgfw.efi"]) + chr(0)).encode("utf-16le")
path = disk + struct.pack("<BBH", 4, 4, 4 + len(name)) + name + bytes([0x7F, 0xFF, 4, 0])
title = ("Windows Boot Manager" + chr(0)).encode("utf-16le")
print((struct.pack("<IH", 1, len(path)) + title + path + b"WINDOWS" + bytes(1)).hex())' "$part_guid")
        # The stamp boot_next_pure.rs makes of the present time, five requests deep.
        stuck=$(python3 -I -c '
import datetime, struct
now = datetime.datetime.now(datetime.timezone.utc)
days = (now.year * 12 + now.month) * 31 + now.day
print(struct.pack("<BQ", 5, ((days * 24 + now.hour) * 60 + now.minute) * 60 + now.second).hex())')

        # Without an entry of its own in the firmware, Windows gets one from
        # LamBoot. BootOrder stays without it.
        cp "$disk" "${work}/winadded.img"
        cp "$disk" "${work}/winstuck.img"
        boot winadded "$wait_secs"
        win_trust "${work}/winadded.img"
        number=$(grep -a -o 'entry=Boot[0-9A-F]*' "${work}/win.trust" | head -1 | cut -c11-)
        next=$(win_var "${work}/winadded.vars" BootNext) order=$(win_var "${work}/winadded.vars" BootOrder)
        boot_vars="${work}/winadded.vars" boot_image="${work}/winadded.img"
        boot winadded2 "$wait_secs" 'lbwindows started'
        if ! has winadded 'lbwindows started' && [ -n "$number" ] && [ "${next^^}" = "${number:2:2}${number:0:2}" ] \
            && ! fold -w4 <<< "${order^^}" | grep -qx "${number:2:2}${number:0:2}" \
            && has winadded2 'lbwindows started' && ! has winadded2 'LamBoot v'; then
            ok "windows-bootnext: without a firmware entry, LamBoot wrote one and the firmware started Windows from it"
        else fail "windows-bootnext: expected an entry outside BootOrder (${order}) and the firmware to start Windows (BootNext is ${next}, the entry ${number:-none})" winadded2; fi

        preset_vars "${work}/win.template" "Boot0007 ${global_guid} ${option}"
        boot_vars="${work}/win.template"
        boot win "$wait_secs"
        win_trust "$disk"
        state=$(win_var "${work}/win.vars" LamBootState) next=$(win_var "${work}/win.vars" BootNext)
        if ! has win 'lbwindows started' && [ "$next" = 0700 ] && [ "$state" = 00 ] \
            && grep -a -q '"windows_boot_next".*entry=Boot0007' "${work}/win.trust" \
            && ! grep -a -q '"image_chainloaded"' "${work}/win.trust"; then
            ok "windows-bootnext: LamBoot asked for Boot0007 and restarted, and that doesn't count as a crash"
        else fail "windows-bootnext: expected BootNext 0700 (is ${next}), LamBootState 00 (is ${state}) and no direct start" win; fi

        boot_vars="${work}/win.vars" boot_image="$disk"
        boot winnext "$wait_secs" 'lbwindows started'
        next=$(win_var "${work}/winnext.vars" BootNext)
        if has winnext 'lbwindows started' && ! has winnext 'LamBoot v' && [ "$next" = - ]; then
            ok "windows-bootnext: the firmware started Windows, and LamBoot didn't run before it"
        else fail "windows-bootnext: expected the firmware to start Windows without LamBoot (BootNext is ${next})" winnext; fi

        # A firmware that keeps coming back without having followed the request.
        preset_vars "${work}/winstuck.template" "Boot0007 ${global_guid} ${option}" \
            "LamBootNextRequests ${lamboot_guid} ${stuck}"
        boot_vars="${work}/winstuck.template" boot_extra=(-rtc base=utc)
        boot winstuck "$wait_secs" 'lbwindows started'
        win_trust "${work}/winstuck.img"
        if has winstuck 'lbwindows started' && grep -a -q 'reason=firmware_ignores_bootnext' "${work}/win.trust" \
            && grep -a -q '"image_chainloaded"' "${work}/win.trust"; then
            ok "windows-bootnext: after five restarts in a row, Windows started directly"
        else fail "windows-bootnext: expected the restarts to end in a direct start" winstuck; fi
    else
        skip "windows-bootnext (grub-mkimage with the x86_64-efi modules, sgdisk or virt-fw-vars not installed)"
    fi
fi

# --- other-disks, esp-mirror, second-lamboot, xbootldr-uki --------------------
# Two disks, each with a GPT: Disk 1 holds LamBoot's ESP (and an XBOOTLDR
# partition where a case needs one), disk 2 another ESP. A GRUB image that
# prints a line and halts stands in for another system's loader.

# gpt_disk OUT ESPIMG NAME [XBOOTLDRIMG]: the ESP image as partition 1, named
# NAME, and a 64 MiB XBOOTLDR at sector 198656.
gpt_disk() {
    local out="$1" esp="$2" name="$3" xboot="${4:-}"
    rm -f "$out"
    dd if=/dev/zero of="$out" bs=1M count=0 seek=170 status=none
    sgdisk -n 1:2048:+96M -t 1:ef00 -c "1:${name}" "$out" >/dev/null
    dd if="$esp" of="$out" bs=512 seek=2048 conv=notrunc status=none
    [ -z "$xboot" ] && return 0
    sgdisk -n 2:198656:+64M -t 2:ea00 "$out" >/dev/null
    dd if="$xboot" of="$out" bs=512 seek=198656 conv=notrunc status=none
}
second_disk() { boot_second="$1"; }
# stand_in OUT LINE: an EFI program that prints LINE and halts.
stand_in() {
    printf 'echo "%s"\nsleep 3\nhalt\n' "$2" > "${work}/standin.cfg"
    grub-mkimage -O x86_64-efi -p /none -c "${work}/standin.cfg" -o "$1" echo sleep halt
}
# windows_on IMG LINE: a Windows stand-in and a store of its own.
windows_on() {
    stand_in "${work}/bootmgfw.efi" "$2"
    printf '%s' "$2" > "${work}/BCD"
    mmd -i "$1" ::/EFI/Microsoft ::/EFI/Microsoft/Boot
    mcopy -i "$1" "${work}/bootmgfw.efi" ::/EFI/Microsoft/Boot/bootmgfw.efi
    mcopy -i "$1" "${work}/BCD" ::/EFI/Microsoft/Boot/BCD
}
two_disk_tools() {
    [ "$arch" = x86_64 ] || { echo "n/a: $1 (x86_64 only; the stand-in is built from this machine's GRUB modules)"; return 1; }
    command -v grub-mkimage >/dev/null 2>&1 && [ -d /usr/lib/grub/x86_64-efi ] && command -v sgdisk >/dev/null 2>&1 \
        || { skip "$1 (grub-mkimage with the x86_64-efi modules or sgdisk not installed)"; return 1; }
}

if want other-disks && two_disk_tools other-disks; then
    img=$(new_esp other1)
    entry "$img" a.conf "Own entry" "console=${console} lbown panic=0"
    img2=$(new_esp other2)
    mdel -i "$img2" "::/EFI/BOOT/${boot_name}"
    windows_on "$img2" "lbotherwin started"

    # Listed, and not the default.
    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
    gpt_disk "${work}/other1.disk" "$img" "EFI system partition"
    gpt_disk "${work}/other2.disk" "$img2" "Games"
    second_disk "${work}/other2.disk"
    boot_image="${work}/other1.disk" boot otherlist "$wait_secs" "ommand line: console=${console} lbown"
    if has otherlist 'Found Windows Boot Manager on' && has otherlist 'Found 2 boot entries' \
        && has otherlist "ommand line: console=${console} lbown" && ! has otherlist 'lbotherwin started'; then
        ok "other-disks: Windows on the second disk is listed, and the own kernel starts"
    else fail "other-disks: expected two entries and the own kernel started" otherlist; fi

    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\ndefault_entry = "windows"\n[loader]\nwindows_start = "direct"\n'
    gpt_disk "${work}/other1.disk" "$img" "EFI system partition"
    second_disk "${work}/other2.disk"
    boot_image="${work}/other1.disk" boot otherwin "$wait_secs" 'lbotherwin started'
    mcopy -n -i "${work}/other1.disk@@1048576" ::/loader/boot-trust.log "${work}/otherwin.trust" 2>/dev/null || : > "${work}/otherwin.trust"
    if has otherwin 'lbotherwin started' && grep -a -q '"image_chainloaded".*partition=' "${work}/otherwin.trust"; then
        ok "other-disks: the second disk's Windows starts, and the trust log names its partition"
    else fail "other-disks: expected the second disk's Windows to start" otherwin; fi

    # Through the firmware: LamBoot writes the entry for that disk's ESP.
    if command -v virt-fw-vars >/dev/null 2>&1; then
        policy "$img" 'version = 1\ndefault_timeout_ms = 1000\ndefault_entry = "windows"\n[loader]\nwindows_start = "bootnext"\n'
        gpt_disk "${work}/other1.disk" "$img" "EFI system partition"
        second_disk "${work}/other2.disk"
        boot_image="${work}/other1.disk" boot othernext "$wait_secs"
        boot_vars="${work}/othernext.vars"
        second_disk "${work}/other2.disk"
        boot_image="${work}/other1.disk" boot othernext2 "$wait_secs" 'lbotherwin started'
        if ! has othernext 'lbotherwin started' && has othernext2 'lbotherwin started' && ! has othernext2 'LamBoot v'; then
            ok "other-disks: the firmware started the second disk's Windows from the entry LamBoot wrote"
        else fail "other-disks: expected a restart and the firmware to start the second disk's Windows" othernext2; fi
    else
        skip "other-disks BootNext case (virt-fw-vars not installed)"
    fi

    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n[discovery]\nother_disks = false\n'
    gpt_disk "${work}/other1.disk" "$img" "EFI system partition"
    second_disk "${work}/other2.disk"
    boot_image="${work}/other1.disk" boot otheroff "$wait_secs" "ommand line: console=${console} lbown"
    if has otheroff 'Found 1 boot entries' && ! has otheroff 'Found Windows Boot Manager on'; then
        ok "other-disks: other_disks = false lists nothing from the second disk"
    else fail "other-disks: expected only the own entry with other_disks = false" otheroff; fi

    # With nothing of its own to start, the menu waits.
    img=$(new_esp alone)
    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
    gpt_disk "${work}/alone.disk" "$img" "EFI system partition"
    second_disk "${work}/other2.disk"
    boot_image="${work}/alone.disk" boot otheralone $((25 * slow))
    if has otheralone 'Found Windows Boot Manager on' && ! has otheralone 'lbotherwin started'; then
        ok "other-disks: with only another disk's loader, nothing starts by itself"
    else fail "other-disks: expected the menu to wait" otheralone; fi
fi

if want esp-mirror && two_disk_tools esp-mirror; then
    img=$(new_esp mirror1)
    entry "$img" a.conf "Own entry" "console=${console} lbown panic=0"
    img2=$(new_esp mirror2)
    mdel -i "$img2" "::/EFI/BOOT/${boot_name}"
    stand_in "${work}/mirrorgrub.efi" "lbmirrorgrub started"
    for i in "$img" "$img2"; do
        mmd -i "$i" ::/EFI/proxmox
        mcopy -i "$i" "${work}/mirrorgrub.efi" ::/EFI/proxmox/grubx64.efi
        # Each ESP's configuration names its own volume serial.
        printf 'search.fs_uuid %s root\n' "$([ "$i" = "$img" ] && echo 1A2B-3C4D || echo 9F00-00AA)" > "${work}/mirror.cfg"
        mcopy -i "$i" "${work}/mirror.cfg" ::/EFI/proxmox/grub.cfg
    done
    mcopy -i "$img2" "${work}/mirrorgrub.efi" "::/EFI/BOOT/${boot_name}"
    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
    gpt_disk "${work}/mirror1.disk" "$img" "EFI system partition"
    gpt_disk "${work}/mirror2.disk" "$img2" "EFI system partition"
    second_disk "${work}/mirror2.disk"
    boot_image="${work}/mirror1.disk" boot mirror "$wait_secs" "ommand line: console=${console} lbown"
    if has mirror 'is the same as one listed already' && has mirror 'Found 2 boot entries'; then
        ok "esp-mirror: a mirrored ESP's GRUB is listed once"
    else fail "esp-mirror: expected the own entry and one GRUB" mirror; fi
fi

if want second-lamboot && two_disk_tools second-lamboot; then
    img=$(new_esp twice1)
    entry "$img" a.conf "Own entry" "console=${console} lbown panic=0"
    img2=$(new_esp twice2)
    # The other LamBoot differs by a byte, as another version would.
    cp "$efi" "${work}/otherlamboot.efi"
    printf 'x' >> "${work}/otherlamboot.efi"
    mcopy -o -i "$img2" "${work}/otherlamboot.efi" "::/EFI/BOOT/${boot_name}"
    mmd -i "$img2" ::/EFI/fedora
    mcopy -i "$img2" "${work}/otherlamboot.efi" ::/EFI/fedora/grubx64.efi
    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
    gpt_disk "${work}/twice1.disk" "$img" "EFI system partition"
    gpt_disk "${work}/twice2.disk" "$img2" "Other"
    second_disk "${work}/twice2.disk"
    boot_image="${work}/twice1.disk" boot twice "$wait_secs" "ommand line: console=${console} lbown"
    if has twice 'Found 1 boot entries'; then
        ok "second-lamboot: another LamBoot on the second disk isn't offered"
    else fail "second-lamboot: expected only the own entry" twice; fi
fi

if want xbootldr-uki && two_disk_tools xbootldr-uki; then
    ukify="${UKIFY:-$(command -v ukify || echo /usr/lib/systemd/ukify)}"
    uki_stub="${UKI_STUB:-/usr/lib/systemd/boot/efi/linux${efi_suffix}.efi.stub}"
    printf 'PRETTY_NAME="CI Linux"\nID=ci\n' > "${work}/xuki-osrel"
    if [ ! -r "$uki_stub" ] || [ ! -r "$ukify" ]; then
        skip "xbootldr-uki (needs systemd's ukify and the $uki_stub EFI stub)"
    elif python3 "$ukify" build --linux "$kernel" --stub "$uki_stub" --cmdline "console=${console} lbxuki panic=0" \
            --os-release "@${work}/xuki-osrel" --output "${work}/xuki.efi" >/dev/null 2>&1; then
        img=$(new_esp xboot)
        policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
        dd if=/dev/zero of="${work}/xbootldr.img" bs=1M count=64 status=none
        mkfs.vfat -n XBOOT "${work}/xbootldr.img" >/dev/null
        mmd -i "${work}/xbootldr.img" ::/EFI ::/EFI/Linux
        mcopy -i "${work}/xbootldr.img" "${work}/xuki.efi" "::/EFI/Linux/a+3.efi"
        gpt_disk "${work}/xboot.disk" "$img" "EFI system partition" "${work}/xbootldr.img"
        boot_image="${work}/xboot.disk" boot xuki "$wait_secs" "ommand line: console=${console} lbxuki"
        names=$(mdir -b -i "${work}/xboot.disk@@101711872" ::/EFI/Linux 2>/dev/null || true)
        if has xuki "ommand line: console=${console} lbxuki" && printf '%s\n' "$names" | grep -Eq '/a\+2-1\.efi$'; then
            ok "xbootldr-uki: the UKI on XBOOTLDR started by default, and its try was taken there"
        else
            printf '%s\n' "$names" >&2
            fail "xbootldr-uki: expected the XBOOTLDR UKI to start and become a+2-1.efi" xuki
        fi
    else
        fail "xbootldr-uki: ukify couldn't build the test UKI" xuki
    fi
fi

# --- handoff-count ------------------------------------------------------------
# A boot handed to another loader marks nothing good, and isn't a crash: GRUB
# boots over one variable store leave the counter alone, the Linux crashes
# around them still reach the threshold, and a loader that comes back with an
# error is judged as any failed entry.
# health_vars NAME: "state counter lastentry" as boot NAME left them, in hex.
health_vars() {
    virt-fw-vars --input "${work}/$1.vars" --output-json "${work}/$1.vars.json" >/dev/null 2>&1 || return 1
    python3 -I -c '
import json, sys
data = {v["name"]: v["data"] for v in json.load(open(sys.argv[1]))["variables"]}
print(*(data.get("LamBoot" + n, "-") for n in ("State", "CrashCount", "LastEntry")))' "${work}/$1.vars.json"
}
if want handoff-count; then
    if [ "$arch" != x86_64 ]; then
        echo "n/a: handoff-count (x86_64 only; the GRUB image is built from this machine's modules)"
    elif command -v grub-mkimage >/dev/null 2>&1 && [ -d /usr/lib/grub/x86_64-efi ] \
        && command -v virt-fw-vars >/dev/null 2>&1; then
        img=$(new_esp handoff)
        grub-mkimage -O x86_64-efi -p /EFI/grub -o "${work}/grubx64.efi" part_gpt fat normal linux serial terminal
        mmd -i "$img" ::/EFI/grub
        mcopy -i "$img" "${work}/grubx64.efi" ::/EFI/grub/grubx64.efi
        printf 'linux /vmlinuz console=%s lbgrub panic=0\nboot\n' "$console" > "${work}/handoff-grub.cfg"
        mcopy -i "$img" "${work}/handoff-grub.cfg" ::/EFI/grub/grub.cfg
        entry "$img" a.conf "Default" "console=${console} lbdefault panic=0"
        entry "$img" b.conf "Fallback" "console=${console} lbfallback panic=0"
        store="$vars_template" seen="" n=0
        # g hands off to GRUB, c is a Linux boot nobody marks good.
        for kind in g g g c g g c c c; do
            n=$((n + 1))
            if [ "$kind" = g ]; then picked=grub; else picked=bls-a; fi
            policy "$img" "version = 1\ndefault_entry = \"${picked}\"\ndefault_timeout_ms = 1000\n[security]\nfallback_order = [\"bls-b\"]\n"
            boot_vars="$store" boot_image="$img"
            boot "handoff${n}" $((wait_secs + 20 * slow)) "ommand line: .*console=${console} lb"
            store="${work}/handoff${n}.vars"
            started=$(grep -a -o -m1 'ommand line: .*lb[a-z]*' "${work}/handoff${n}.serial" | grep -o 'lb[a-z]*$')
            seen="${seen}${started:-nothing} "
            case "$n" in
                3) after_three=$(health_vars "handoff$n") ;;
                6) after_six=$(health_vars "handoff$n") ;;
            esac
        done
        if [ "$seen" = "lbgrub lbgrub lbgrub lbdefault lbgrub lbgrub lbdefault lbdefault lbfallback " ] \
            && [ "$after_three" = "00 00 -" ] && [ "$after_six" = "00 01 626c732d61" ]; then
            ok "handoff-count: GRUB boots count nothing, and three crashes around them still reach the fallback"
        else
            echo "started: ${seen}; after boot 3: ${after_three}; after boot 6: ${after_six}" >&2
            fail "handoff-count: expected the counter to move only for the Linux crashes" "handoff$n"
        fi

        # systemd's addon stub is an EFI image whose entry point only returns
        # an error, which is what a loader that gives up looks like from here.
        addon="${ADDON_STUB:-/usr/lib/systemd/boot/efi/addon${efi_suffix}.efi.stub}"
        if [ -r "$addon" ]; then
            img=$(new_esp handback)
            mmd -i "$img" ::/EFI/grub
            mcopy -i "$img" "$addon" ::/EFI/grub/grubx64.efi
            policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
            boot handback $((wait_secs / 2)) "didn't start, or was left"
            if has handback "didn't start, or was left" && [ "$(health_vars handback)" = "01 00 67727562" ]; then
                ok "handoff-count: a loader that comes back with an error leaves the boot counted"
            else fail "handoff-count: expected 'didn't start, or was left' with the state back at booting, got $(health_vars handback)" handback; fi
        else
            skip "handoff-count (no systemd addon stub at ${addon} for a loader that returns an error)"
        fi
    else
        skip "handoff-count (grub-mkimage, the x86_64-efi modules or virt-fw-vars not installed)"
    fi
fi

# --- grub-exit ----------------------------------------------------------------
# Debian's GRUB returns success from `exit`, Ubuntu 24.04's an error. Either way
# the menu comes back and waits: As the default entry, GRUB would start again
# after a second.
# Long enough for a one-second timeout to start the default entry again.
stay_at_menu() { sleep $((10 + 20 * slow)); }
if want grub-exit; then
    if [ "$arch" != x86_64 ]; then
        echo "n/a: grub-exit (x86_64 only; the GRUB image is built from this machine's modules)"
    elif command -v grub-mkimage >/dev/null 2>&1 && [ -d /usr/lib/grub/x86_64-efi ] \
        && command -v virt-fw-vars >/dev/null 2>&1; then
        img=$(new_esp leftgrub)
        grub-mkimage -O x86_64-efi -p /EFI/grub -o "${work}/leftgrub.efi" part_gpt fat normal minicmd echo serial terminal
        mmd -i "$img" ::/EFI/grub
        mcopy -i "$img" "${work}/leftgrub.efi" ::/EFI/grub/grubx64.efi
        printf 'echo "lbgrubexit"\nexit\n' > "${work}/leftgrub.cfg"
        mcopy -i "$img" "${work}/leftgrub.cfg" ::/EFI/grub/grub.cfg
        policy "$img" 'version = 1\ndefault_entry = "grub"\ndefault_timeout_ms = 1000\n'
        boot_during=stay_at_menu
        boot leftgrub "$wait_secs" "was left"
        left=$(grep -a -c 'lbgrubexit' "${work}/leftgrub.serial" || true)
        if [ "$left" = 1 ] && has leftgrub "was left" && [ "$(health_vars leftgrub)" = "01 00 67727562" ]; then
            ok "grub-exit: GRUB left with exit comes back to a menu that waits, and the boot stays counted"
        else fail "grub-exit: expected GRUB to be left once and the menu to wait, got ${left} times, $(health_vars leftgrub)" leftgrub; fi
    else
        skip "grub-exit (grub-mkimage, the x86_64-efi modules or virt-fw-vars not installed)"
    fi
fi

# --- crash-loop ---------------------------------------------------------------
# Two boots never marked good, then a third: The counter reaches the default
# threshold, and the fallback entry starts instead of the default.
if want crash-loop; then
    if command -v virt-fw-vars >/dev/null 2>&1; then
        img=$(new_esp crash)
        entry "$img" a.conf "Default" "console=${console} lbdefault panic=0"
        entry "$img" b.conf "Fallback" "console=${console} lbfallback panic=0"
        policy "$img" 'version = 1\ndefault_entry = "bls-a"\n[security]\nfallback_order = ["bls-b"]\n'
        preset_vars "${work}/crash.template" \
            "LamBootState ${lamboot_guid} 01" "LamBootCrashCount ${lamboot_guid} 02"
        boot_vars="${work}/crash.template"
        boot crash "$wait_secs" "ommand line: console=${console} lb"
        if has crash "ommand line: console=${console} lbfallback"; then
            ok "crash-loop: at the threshold the fallback entry started"
        else fail "crash-loop: expected the fallback entry after a preset crash count" crash; fi
    else
        skip "crash-loop (virt-fw-vars not installed)"
    fi
fi

# --- vendor-grub --------------------------------------------------------------
if want vendor-grub; then
    signed_grub="${SIGNED_GRUB:-/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed}"
    if [ "$arch" != x86_64 ]; then
        echo "n/a: vendor-grub (x86_64 only)"
    elif [ ! -r "$signed_grub" ]; then
        skip "vendor-grub (needs Debian's signed GRUB)"
    else
        img=$(new_esp vendorgrub)
        entry "$img" a.conf "Entry A" "console=${console} lba panic=0"
        mmd -i "$img" ::/EFI/debian
        mcopy -i "$img" "$signed_grub" ::/EFI/debian/grubx64.efi
        printf 'linux /vmlinuz console=%s lbvg panic=0\nboot\n' "$console" > "${work}/vendor-grub.cfg"
        mcopy -i "$img" "${work}/vendor-grub.cfg" ::/EFI/debian/grub.cfg
        policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
        boot vendorgrub "$wait_secs" "ommand line: console=${console} lb"
        if has vendorgrub 'Found Debian GRUB' && has vendorgrub "ommand line: console=${console} lba"; then
            ok "vendor-grub: the vendor's GRUB is listed and isn't the default"
        else fail "vendor-grub: expected a Debian GRUB entry and Entry A to start" vendorgrub; fi
        policy "$img" 'version = 1\ndefault_entry = "grub-debian"\ndefault_timeout_ms = 1000\n'
        boot_image="$img" boot vendorgrub2 "$wait_secs" "ommand line: .*console=${console} lbvg"
        if has vendorgrub2 "ommand line: .*console=${console} lbvg"; then
            ok "vendor-grub: its entry starts that GRUB, which reads its own grub.cfg"
        else fail "vendor-grub: expected the vendor's GRUB to start the kernel its grub.cfg names" vendorgrub2; fi
    fi
fi

# --- signed-pe and secure-boot ------------------------------------------------
# tools/sign-lamboot.sh runs on a scratch tree with a key made for this run, so
# it's the release script that signs, and nothing secret is involved.
# The number of lines of NAME's serial log that match PATTERN reaches COUNT.
serial_reaches() {
    local waited=0
    while [ "$(grep -a -c -- "$2" "${work}/$1.serial" 2>/dev/null || true)" -lt "${3:-1}" ]; do
        [ "$waited" -lt $((40 * slow)) ] || return 1
        sleep 1
        waited=$((waited + 1))
    done
    sleep 1
}
# At the first countdown nothing is pressed. At shim's error box Enter, and at
# the countdown after it a key, then the certificate from the disk.
enroll_from_disk() {
    serial_reaches "$1" 'Verification failed' || return 0
    press_keys ret
    serial_reaches "$1" 'Press any key to perform MOK' 2 || return 0
    press_keys down
    serial_reaches "$1" 'Enroll key from disk' || return 0
    press_keys down ret
    serial_reaches "$1" 'Select Key' || return 0
    press_keys ret
    serial_reaches "$1" 'lamboot-certificate\.der' || return 0
    press_keys down ret
    serial_reaches "$1" 'View key 0' || return 0
    press_keys down ret
    serial_reaches "$1" 'Enroll the key' || return 0
    press_keys down ret
    sleep 2
    press_keys ret
    sleep 5
}
# Nothing at either countdown, only Enter at each of shim's error boxes.
leave_the_prompt() {
    serial_reaches "$1" 'Verification failed' || return 0
    press_keys ret
    serial_reaches "$1" 'Press any key to perform MOK' 2 || return 0
    serial_reaches "$1" 'Verification failed' 2 || return 0
    press_keys ret
    serial_reaches "$1" 'MARKER-DISTRO-GRUB' || return 0
}
# staged_vars OUT CERT: the Secure Boot template with LamBoot's entry, then the
# distribution's, and the request `mokutil --import CERT` leaves behind.
staged_vars() {
    python3 -I - "$1.json" "$2" "$shim_guid" <<'PYEOF'
import hashlib, json, struct, sys
der = open(sys.argv[2], "rb").read()
x509 = bytes.fromhex("a159c0a5e494a74a87b5ab155c2bf072")
request = x509 + struct.pack("<III", 44 + len(der), 0, 16 + len(der)) + bytes(16) + der
auth = hashlib.sha256(request + "throwaway".encode("utf-16le")).digest()
with open(sys.argv[1], "w") as out:
    json.dump({"version": 2, "variables": [{"name": n, "guid": sys.argv[3], "attr": 7, "data": d.hex()}
               for n, d in (("MokNew", request), ("MokAuth", auth))]}, out)
PYEOF
    virt-fw-vars --input "$sb_vars_template" --output "$1" --sb --set-json "$1.json" \
        --append-boot-filepath '\EFI\LamBoot\shimx64.efi' \
        --append-boot-filepath '\EFI\debian\shimx64.efi' >/dev/null 2>&1
}
# missed_prompt SIGNED-LOADER CERT: once per shim, with the MokManager of it.
missed_prompt() {
    local signed="$1" cert="$2" which shim mm run img der="${work}/certificate.der"
    local signed_grub="${SIGNED_GRUB:-/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed}"
    openssl x509 -in "$cert" -outform DER -out "$der"
    for which in "" old; do
        if [ -z "$which" ]; then
            shim="${SHIM:-/usr/lib/shim/shimx64.efi.signed}" mm="${MOKMANAGER:-/usr/lib/shim/mmx64.efi.signed}"
        else
            shim="${OLD_SHIM:-}" mm="${OLD_MOKMANAGER:-}"
            [ -n "$shim" ] || continue
        fi
        if ! { [ -r "$shim" ] && [ -r "$mm" ] && [ -r "$signed_grub" ] && [ -r "$sb_code" ] \
               && [ -r "$sb_vars_template" ] && command -v virt-fw-vars >/dev/null 2>&1; }; then
            skip "missed-prompt${which:+ (old shim)} (needs a signed shim and its MokManager, Debian's signed GRUB, Secure Boot firmware and virt-fw-vars)"
            continue
        fi
        run="missed${which}"
        staged_vars "${work}/${run}.template" "$der"
        img=$(new_esp "$run")
        mdel -i "$img" "::/EFI/BOOT/${boot_name}"
        mmd -i "$img" ::/EFI/debian
        mcopy -i "$img" "$der" ::/lamboot-certificate.der
        mcopy -i "$img" "$shim" ::/EFI/LamBoot/shimx64.efi
        mcopy -i "$img" "$mm" ::/EFI/LamBoot/mmx64.efi
        mcopy -i "$img" "$signed" ::/EFI/LamBoot/grubx64.efi
        mcopy -i "$img" "$shim" ::/EFI/debian/shimx64.efi
        mcopy -i "$img" "$mm" ::/EFI/debian/mmx64.efi
        mcopy -i "$img" "$signed_grub" ::/EFI/debian/grubx64.efi
        printf 'echo MARKER-DISTRO-GRUB\nsleep 600\n' > "${work}/marker.cfg"
        mcopy -i "$img" "${work}/marker.cfg" ::/EFI/debian/grub.cfg

        boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/${run}.template"
        boot_monitor="unix:${work}/monitor.sock,server=on,wait=off" boot_during=leave_the_prompt boot_image="$img"
        boot "${run}-nobody" "$wait_secs" 'Press any key to perform MOK'
        if has "${run}-nobody" 'MARKER-DISTRO-GRUB' \
           && ! virt-fw-vars --input "${work}/${run}-nobody.vars" --print 2>/dev/null | grep -Eq '^Mok(New|Auth) '; then
            ok "missed-prompt${which:+ (old shim)}: the request is gone, and past shim's errors the next boot entry starts"
        else fail "missed-prompt${which:+ (old shim)}: expected no request left and the next boot entry to start" "${run}-nobody"; fi

        boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/${run}.template"
        boot_monitor="unix:${work}/monitor.sock,server=on,wait=off" boot_during=enroll_from_disk boot_image="$img"
        boot "${run}-disk" "$wait_secs" 'Press any key to perform MOK'
        boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/${run}-disk.vars"
        boot_image="$img" boot "${run}-after" "$wait_secs" 'LamBoot v'
        if has "${run}-after" 'Secure Boot: active'; then
            ok "missed-prompt${which:+ (old shim)}: lamboot-certificate.der enrolled from the disk, and LamBoot starts"
        else fail "missed-prompt${which:+ (old shim)}: expected LamBoot after enrolling from the disk" "${run}-disk"; fi
    done
}

# shim_pcr4 SIGNED-LOADER CERT: shim measures every image it's asked to verify
# into PCR 4. Two starts of one kernel, the second with two more images in the
# menu, have to measure the same.
shim_pcr4() {
    local shim="${SHIM:-/usr/lib/shim/shimx64.efi.signed}" run img
    if ! { [ -r "$shim" ] && [ -r "$sb_code" ] && [ -r "$sb_vars_template" ] && tpm_ready \
           && command -v virt-fw-vars >/dev/null 2>&1 \
           && sbverify --list "$kernel" 2>/dev/null | grep -q 'Debian Secure Boot'; }; then
        skip "shim-pcr4 (needs a signed shim, Debian's signed kernel, Secure Boot firmware, swtpm and virt-fw-vars)"
        return
    fi
    virt-fw-vars --input "$sb_vars_template" --output "${work}/shimpcr.template" \
        --add-mok 6fd1a7a6-8e1e-4d4e-9b5b-4f9f3ad2c1a0 "$2" --sb >/dev/null 2>&1
    for run in one three; do
        img=$(new_esp "shimpcr-${run}")
        mcopy -o -i "$img" "$shim" ::/EFI/BOOT/BOOTX64.EFI
        mcopy -i "$img" "$1" ::/EFI/BOOT/grubx64.efi
        entry "$img" a.conf "Entry A" "console=${console} lbshimpcr panic=0"
        if [ "$run" = three ]; then
            mcopy -i "$img" "$1" ::/signed.efi
            mcopy -i "$img" "$efi" ::/unsigned.efi
            printf 'title Signed\nversion 1\nlinux /signed.efi\noptions x\n' > "${work}/b.conf"
            printf 'title Unsigned\nversion 1\nlinux /unsigned.efi\noptions x\n' > "${work}/c.conf"
            mcopy -i "$img" "${work}/b.conf" "${work}/c.conf" ::/loader/entries/
        fi
        policy "$img" 'version = 1\ndefault_entry = "a.conf"\ndefault_timeout_ms = 1000\n'
        boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/shimpcr.template"
        tpm_start "shimpcr-${run}"
        boot_image="$img" boot "shimpcr-${run}" "$wait_secs" "ommand line: .*console=${console} lbshimpcr"
        tpm_stop "shimpcr-${run}"
    done
    if has shimpcr-three "ommand line: .*console=${console} lbshimpcr" && has shimpcr-three 'Secure Boot: active (via shim)' \
        && [ -n "$(extends shimpcr-one 4)" ] && same_extends shimpcr-three shimpcr-one 4; then
        ok "shim-pcr4: what else is in the menu doesn't change PCR 4"
    else fail "shim-pcr4: expected the same PCR 4 events with one image in the menu and with three" shimpcr-three; fi
    mcopy -n -i "$img" ::/loader/boot-trust.log "${work}/shimpcr.trust" 2>/dev/null || true
    if [ "$(grep -o 'entry_id=[^ ]* severity=warning msg=Not signed for Secure Boot' "${work}/shimpcr.trust" | cut -d' ' -f1 | xargs)" = entry_id=bls-c ]; then
        ok "shim-pcr4: the menu marks the image without a signature, and only that one"
    else grep -o 'entry_id=.*Not signed[^"]*' "${work}/shimpcr.trust" >&2 || true; fail "shim-pcr4: expected the unsigned image alone to be marked" shimpcr-three; fi
}

# shim_uki SIGNED-LOADER CERT KEY SHIM RUN: a signed UKI whose kernel has no
# signature of its own starts under shim, and PCR 4 takes what lamboot-pcrlock
# describes.
shim_uki() {
    local signed="$1" cert="$2" key="$3" shim="$4" run="$5" img which=""
    local ukify="${UKIFY:-$(command -v ukify || echo /usr/lib/systemd/ukify)}"
    local uki_stub="${UKI_STUB:-/usr/lib/systemd/boot/efi/linux${efi_suffix}.efi.stub}"
    [ -z "$run" ] || which=" (old shim)"
    pcrlock_ready "shim-uki${which}" || return 0
    if ! { [ -r "$shim" ] && [ -r "$sb_code" ] && [ -r "$sb_vars_template" ] && [ -r "$ukify" ] && [ -r "$uki_stub" ] \
           && command -v virt-fw-vars && command -v sbattach; } >/dev/null 2>&1; then
        skip "shim-uki${which} (needs a signed shim, Secure Boot firmware, virt-fw-vars, sbattach, ukify and the EFI stub)"
        return
    fi
    cp "$kernel" "${work}/bare-vmlinuz"
    while sbattach --remove "${work}/bare-vmlinuz" >/dev/null 2>&1; do :; done
    python3 "$ukify" build --linux "${work}/bare-vmlinuz" --stub "$uki_stub" --cmdline "console=${console} lbshimuki panic=0" \
        --secureboot-private-key "$key" --secureboot-certificate "$cert" --no-sign-kernel \
        --output "${work}/shimuki.efi" >"${work}/shimuki.log" 2>&1 \
        || { cat "${work}/shimuki.log" >&2; fail "shim-uki${which}: couldn't build the UKI" shimuki; return; }
    virt-fw-vars --input "$sb_vars_template" --output "${work}/shimuki${run}.template" \
        --add-mok 6fd1a7a6-8e1e-4d4e-9b5b-4f9f3ad2c1a0 "$cert" --sb >/dev/null 2>&1
    img=$(new_esp "shimuki${run}")
    mcopy -o -i "$img" "$shim" ::/EFI/BOOT/BOOTX64.EFI
    mcopy -i "$img" "$signed" ::/EFI/BOOT/grubx64.efi
    mcopy -i "$img" "$shim" ::/EFI/LamBoot/shimx64.efi
    mmd -i "$img" ::/EFI/Linux
    mcopy -i "$img" "${work}/shimuki.efi" ::/EFI/Linux/u.efi
    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
    boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/shimuki${run}.template"
    predict_sb=1 predict_boot "shimuki${run}" "$img" "$signed" "ommand line: .*console=${console} lbshimuki" 4 5
}

if want signed-pe || want secure-boot || want shim-chain || want missed-prompt || want shim-pcr4 || want shim-uki; then
    if [ "$arch" != x86_64 ]; then
        echo "n/a: signed-pe and secure-boot (x86_64 only; the aarch64 variables template isn't enrolled)"
    elif ! { command -v sbsign && command -v sbverify && command -v llvm-objcopy && command -v openssl; } >/dev/null 2>&1; then
        skip "signed-pe, secure-boot (sbsign, llvm-objcopy or openssl not installed)"
    else
        sign_tree="${work}/sign"
        mkdir -p "${sign_tree}/keys" "${sign_tree}/dist/EFI/LamBoot" "${sign_tree}/target/x86_64-unknown-uefi/release"
        repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=LamBoot CI throwaway db" \
            -keyout "${sign_tree}/keys/db.key" -out "${sign_tree}/keys/db.crt" 2>/dev/null
        cp "$efi" "${sign_tree}/target/x86_64-unknown-uefi/release/lambootx64.efi"
        cp "${repo}/packaging/sbat.csv" "${sign_tree}/dist/sbat.csv"
        if (cd "$sign_tree" && LAMBOOT_SIGN_KEY="${sign_tree}/keys/db.key" LAMBOOT_SINGLE_CERT=1 \
                bash "${repo}/tools/sign-lamboot.sh") > "${work}/sign.log" 2>&1; then
            signed="${sign_tree}/dist/EFI/LamBoot/lambootx64-signed.efi"
        else
            signed=""
            echo "--- sign-lamboot.sh output ---" >&2; tail -n 15 "${work}/sign.log" >&2
        fi
        if [ -z "$signed" ]; then
            failed=1; echo "FAIL: sign-lamboot.sh didn't sign the loader with a throwaway key" >&2
        else
            if want signed-pe; then
                img=$(new_esp signedpe)
                mcopy -o -i "$img" "$signed" ::/EFI/BOOT/BOOTX64.EFI
                boot signedpe "$wait_secs" 'LamBoot v'
                if has signedpe 'LamBoot v'; then ok "signed-pe: the signed loader with its SBAT section starts"
                else fail "signed-pe: the signed loader didn't start with Secure Boot off" signedpe; fi
            fi
            if want secure-boot; then
                if [ -r "$sb_code" ] && [ -r "$sb_vars_template" ] && command -v virt-fw-vars >/dev/null 2>&1; then
                    virt-fw-vars --input "$sb_vars_template" --output "${work}/sb.vars" \
                        --add-db 6fd1a7a6-8e1e-4d4e-9b5b-4f9f3ad2c1a0 "${sign_tree}/keys/db.crt" --sb >/dev/null 2>&1
                    img=$(new_esp sbsigned)
                    mcopy -o -i "$img" "$signed" ::/EFI/BOOT/BOOTX64.EFI
                    boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/sb.vars"
                    boot sbsigned "$wait_secs" 'LamBoot v'
                    # The control: the same firmware and variables, the loader as built.
                    img=$(new_esp sbunsigned)
                    boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/sb.vars"
                    boot sbunsigned $((wait_secs / 2)) 'No bootable option'
                    if has sbsigned 'LamBoot v' && has sbsigned 'Secure Boot: active (direct signing)'; then
                        ok "secure-boot: the loader signed by the enrolled certificate starts under enforcing firmware"
                    else fail "secure-boot: expected the signed loader to start with Secure Boot active" sbsigned; fi
                    if has sbunsigned 'Access Denied' && ! has sbunsigned 'LamBoot v'; then
                        ok "secure-boot: the unsigned loader is refused by the firmware"
                    else fail "secure-boot: the unsigned loader started under enforcing firmware" sbunsigned; fi
                else
                    skip "secure-boot (no Secure Boot firmware at ${sb_code}, or no virt-fw-vars)"
                fi
            fi
            if want missed-prompt; then
                missed_prompt "$signed" "${sign_tree}/keys/db.crt"
            fi
            if want shim-pcr4; then
                shim_pcr4 "$signed" "${sign_tree}/keys/db.crt"
            fi
            if want shim-uki; then
                shim_uki "$signed" "${sign_tree}/keys/db.crt" "${sign_tree}/keys/db.key" "${SHIM:-/usr/lib/shim/shimx64.efi.signed}" ""
                [ -z "${OLD_SHIM:-}" ] || shim_uki "$signed" "${sign_tree}/keys/db.crt" "${sign_tree}/keys/db.key" "$OLD_SHIM" old
            fi
            # Once with the shim distributions ship now and once with OLD_SHIM, one
            # before 16, which replaces boot services and halts a system whose
            # loader never asked it to verify anything.
            for shim in "${SHIM:-/usr/lib/shim/shimx64.efi.signed}" "${OLD_SHIM:-}"; do
                want shim-chain && [ -n "$shim" ] || continue
                which="" run=""; [ "$shim" != "${OLD_SHIM:-}" ] || { which=" (old shim)"; run=old; }
                signed_grub="${SIGNED_GRUB:-/usr/lib/grub/x86_64-efi-signed/grubx64.efi.signed}"
                signed_kernel="${SIGNED_KERNEL:-$kernel}"
                if [ -r "$shim" ] && [ -r "$signed_grub" ] && [ -r "$sb_code" ] && [ -r "$sb_vars_template" ] \
                    && command -v virt-fw-vars >/dev/null 2>&1 \
                    && sbverify --list "$signed_kernel" 2>/dev/null | grep -q 'Debian Secure Boot'; then
                    # Microsoft's key starts shim, shim's MOK list holds the
                    # throwaway key LamBoot is signed with, and Debian's signed
                    # GRUB asks shim's protocol to verify Debian's kernel.
                    virt-fw-vars --input "$sb_vars_template" --output "${work}/shim${run}.template" \
                        --add-mok 6fd1a7a6-8e1e-4d4e-9b5b-4f9f3ad2c1a0 "${sign_tree}/keys/db.crt" --sb >/dev/null 2>&1
                    img=$(new_esp "shimchain${run}")
                    mcopy -o -i "$img" "$shim" ::/EFI/BOOT/BOOTX64.EFI
                    mcopy -i "$img" "$signed" ::/EFI/BOOT/grubx64.efi
                    mmd -i "$img" ::/EFI/grub ::/EFI/debian
                    mcopy -i "$img" "$signed_grub" ::/EFI/grub/grubx64.efi
                    mcopy -i "$img" "$signed_kernel" ::/vmlinuz
                    printf 'linux /vmlinuz console=%s lbshim panic=0\nboot\n' "$console" > "${work}/shim-grub.cfg"
                    mcopy -i "$img" "${work}/shim-grub.cfg" ::/EFI/debian/grub.cfg
                    policy "$img" 'version = 1\ndefault_entry = "grub"\ndefault_timeout_ms = 1000\n'
                    boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/shim${run}.template"
                    boot "shimchain${run}" "$wait_secs" "ommand line: .*console=${console} lbshim"
                    if has "shimchain${run}" 'Secure Boot: active' && has "shimchain${run}" "ommand line: .*console=${console} lbshim"; then
                        ok "shim-chain${which}: under shim, GRUB started from LamBoot verified and started the kernel"
                    else fail "shim-chain${which}: expected shim, LamBoot, GRUB and the kernel under Secure Boot" "shimchain${run}"; fi
                    # The same GRUB in its vendor's directory beside a shim.
                    mcopy -i "$img" "$shim" ::/EFI/debian/shimx64.efi
                    mcopy -i "$img" "$signed_grub" ::/EFI/debian/grubx64.efi
                    policy "$img" 'version = 1\ndefault_entry = "grub-debian"\ndefault_timeout_ms = 1000\n'
                    boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/shim${run}.template"
                    boot_image="$img" boot "shimvendor${run}" "$wait_secs" "ommand line: .*console=${console} lbshim"
                    if has "shimvendor${run}" 'Found Debian GRUB at .*shimx64' && has "shimvendor${run}" "ommand line: .*console=${console} lbshim"; then
                        ok "shim-chain${which}: the vendor's entry starts its shim, then its GRUB and the kernel"
                    else fail "shim-chain${which}: expected the Debian GRUB entry to start through its shim" "shimvendor${run}"; fi
                    # A second stage that comes back with an error, as Fedora's
                    # GRUB does on `exit`: Its shim goes, and the first one puts
                    # its protocol back. A systemd add-on is a signed image
                    # that does nothing else. Then LamBoot starts a kernel
                    # that only the first shim's protocol can verify.
                    addon_stub="${ADDON_STUB:-/usr/lib/systemd/boot/efi/addonx64.efi.stub}"
                    ukify="${UKIFY:-$(command -v ukify || echo /usr/lib/systemd/ukify)}"
                    if [ -r "$addon_stub" ] && [ -r "$ukify" ] \
                        && python3 "$ukify" build --stub "$addon_stub" --cmdline lbreturns \
                            --output "${work}/returns-unsigned.efi" >/dev/null 2>&1 \
                        && sbsign --key "${sign_tree}/keys/db.key" --cert "${sign_tree}/keys/db.crt" \
                            --output "${work}/returns.efi" "${work}/returns-unsigned.efi" >/dev/null 2>&1; then
                        mcopy -o -i "$img" "${work}/returns.efi" ::/EFI/debian/grubx64.efi
                        mmd -D s -i "$img" ::/loader/entries >/dev/null 2>&1 || true
                        entry "$img" a.conf "Entry" "console=${console} lbafter panic=0"
                        boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/shim${run}.template"
                        boot_image="$img" boot "shimexit${run}" "$wait_secs" "ommand line: .*console=${console} lbafter"
                        if has "shimexit${run}" "ommand line: .*console=${console} lbafter" \
                            && ! has "shimexit${run}" 'Could not install security protocol'; then
                            ok "shim-chain${which}: a second shim that comes back with an error returns to LamBoot"
                        else fail "shim-chain${which}: expected LamBoot to go on after the second shim's error" "shimexit${run}"; fi
                    else
                        skip "shim-chain${which} return (needs ukify and the systemd add-on stub)"
                    fi
                else
                    skip "shim-chain${which} (needs a signed shim, Debian's signed GRUB and kernel, Secure Boot firmware and virt-fw-vars)"
                fi
            done
        fi
    fi
fi

# --- uki-entry and bootctl ----------------------------------------------------
# A .conf entry with `uki` and `profile` starts that profile of the UKI, and
# the systemd bootctl of the guest it boots into agrees with the identifiers
# LamBoot publishes: nothing LamBoot lists is unknown to it. `bootctl
# set-default` then picks what starts next, the random seed file changes at
# every boot and the kernel finds the seed table, and an entry that names a
# profile the UKI lacks never starts by itself.

# guest_modules ROOT MODULE...: copies the test kernel's modules, with what they
# need, to ROOT/lib and lists them in ROOT/modules in load order. A module built
# into the kernel needs no file. A CI container has no modules of its own, so
# the ones unpacked for the LVM guest serve when that's the same kernel.
guest_modules() {
    local root="$1" dir base version file name module; shift
    dir="/lib/modules/${kernel##*vmlinuz-}"
    if [ ! -d "$dir" ]; then
        if cmp -s "$kernel" "$lvm_kernel"; then dir="$lvm_modules"; else dir="/lib/modules/$(uname -r)"; fi
    fi
    [ -d "$dir" ] || { echo "no modules for the test kernel $kernel at $dir" >&2; return 1; }
    version=$(basename "$dir")
    base=/
    if [ ! -r "$dir/modules.dep" ]; then
        # An unpacked package has no modules.dep, and modprobe wants BASE/lib/modules/VERSION.
        base="${work}/guest-modules"
        if [ ! -d "${base}/lib/modules/${version}" ]; then
            mkdir -p "${base}/lib/modules"
            cp -as "$(realpath "$dir")" "${base}/lib/modules/${version}" || return 1
            /sbin/depmod -b "$base" "$version" || return 1
        fi
    fi
    mkdir -p "$root/lib"
    : > "$root/modules"
    for module in "$@"; do
        /sbin/modprobe -d "$base" -S "$version" --show-depends "$module" > "${work}/depends" \
            || { echo "the test kernel has no module $module at $dir" >&2; return 1; }
        while read -r file; do
            name="$(basename "$file")"
            case "$file" in
                *.xz) name="${name%.xz}"; xz -dc "$file" > "$root/lib/$name" ;;
                *.zst) name="${name%.zst}"; zstd -qdc "$file" > "$root/lib/$name" ;;
                *) cp -L "$file" "$root/lib/$name" ;;
            esac || return 1
            grep -qxF "/lib/$name" "$root/modules" || echo "/lib/$name" >> "$root/modules"
        done < <(awk '$1 == "insmod" { print $2 }' "${work}/depends")
    done
}

# bli_initramfs OUT: busybox, the host's bootctl and the modules it takes to
# mount the disk and efivarfs. The init prints what the guest sees.
bli_initramfs() {
    local out="$1" root="${work}/bli-root" file
    mkdir -p "$root"/{bin,proc,sys,dev,boot,lib}
    cp "$(command -v busybox)" "$root/bin/busybox"
    for file in $(ldd "$bootctl" | grep -o '/[^ )]*'); do
        mkdir -p "$root$(dirname "$file")"
        cp -L "$file" "$root$file"
    done
    cp "$bootctl" "$root/bin/bootctl"
    guest_modules "$root" ahci sd_mod vfat nls_cp437 nls_ascii efivarfs || return 1
    cat > "$root/init" <<'INIT'
#!/bin/busybox sh
/bin/busybox --install -s /bin
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev
while read -r module; do insmod "$module"; done < /modules
mount -t efivarfs efivarfs /sys/firmware/efi/efivars
sleep 3
mount -t vfat /dev/sda /boot
export SYSTEMD_RELAX_ESP_CHECKS=1 SYSTEMD_PAGER=cat SYSTEMD_COLORS=0
echo LB-LIST-BEGIN
bootctl --esp-path=/boot list --json=pretty
echo LB-LIST-END
case "$(cat /proc/cmdline)" in
    *lbp1*) bootctl --esp-path=/boot set-default plain.conf && echo LB-DEFAULT-SET ;;
esac
umount /boot
sync
echo LB-DONE
poweroff -f
INIT
    chmod +x "$root/init"
    (cd "$root" && find . | cpio -o -H newc --quiet | gzip) > "$out"
}

# bli_agrees NAME: every entry the guest's bootctl shows that LamBoot listed
# is one bootctl found on the disk too.
bli_agrees() {
    python3 -I - "${work}/$1.serial" <<'PYEOF'
import json, re, sys
text = open(sys.argv[1], errors="replace").read().replace("\r", "")
body = text.split("LB-LIST-BEGIN\n", 1)[1].split("LB-LIST-END", 1)[0]
body = re.sub(r"(?m)^\[ *\d+\.\d+\].*\n", "", body)
entries = json.loads(body[body.index("["):])
by_id = {e["id"]: e for e in entries}
print("    bootctl:", " ".join(f"{e['id']}({e['type']})" for e in entries))
ours = ["plain.conf", "second.conf", "broken.conf"]
bad = [i for i in ours if i not in by_id or by_id[i]["type"] != "type1"]
bad += [e["id"] for e in entries if e["type"] == "loader" and not e["id"].startswith("auto-")]
selected = [e["id"] for e in entries if e.get("isSelected")]
if bad or len(selected) != 1:
    sys.exit(f"disagreement: {bad} selected={selected}")
PYEOF
}

if want uki-entry; then
    bootctl="${BOOTCTL:-$(command -v bootctl || true)}"
    ukify="${UKIFY:-$(command -v ukify || echo /usr/lib/systemd/ukify)}"
    uki_stub="${UKI_STUB:-/usr/lib/systemd/boot/efi/linux${efi_suffix}.efi.stub}"
    if [ "$arch" != x86_64 ]; then
        echo "n/a: uki-entry (x86_64 only; the guest runs this machine's bootctl)"
    elif [ ! -r "$uki_stub" ] || [ ! -r "$ukify" ] || ! command -v busybox cpio >/dev/null || [ ! -x "$bootctl" ]; then
        skip "uki-entry needs ukify, the $uki_stub EFI stub, busybox, bootctl and cpio"
    elif [ "$(grep -a -o 'systemd-stub [0-9][0-9]*' "$uki_stub" | head -n 1 | cut -d' ' -f2)" -lt 257 ]; then
        echo "n/a: uki-entry (this stub is older than systemd 257, which brought UKI profiles)"
    elif ! bli_initramfs "${work}/bli.cpio.gz"; then
        skip "uki-entry (its guest couldn't be built)"
    else
        if python3 "$ukify" build --profile 'ID=rescue' \
                --cmdline "console=${console} lbp1 panic=1" --output "${work}/p1.efi" >"${work}/ukify.log" 2>&1 \
            && python3 "$ukify" build --linux "$kernel" --initrd "${work}/bli.cpio.gz" --stub "$uki_stub" \
                --profile 'ID=main' --cmdline "console=${console} lbp0 panic=1" \
                --join-profile "${work}/p1.efi" --output "${work}/u.efi" >>"${work}/ukify.log" 2>&1; then
            img=$(new_esp ukientry)
            mmd -i "$img" ::/loader ::/loader/entries ::/EFI/Linux
            mcopy -i "$img" "${work}/u.efi" ::/EFI/Linux/u.efi
            printf 'title Second\nversion 7\nuki /EFI/Linux/u.efi\nprofile 1\nextra /none.cred\n' > "${work}/second.conf"
            printf 'title Plain\nversion 5\nuki /EFI/Linux/u.efi\n' > "${work}/plain.conf"
            printf 'title Broken\nversion 99\nuki /EFI/Linux/u.efi\nprofile 7\n' > "${work}/broken.conf"
            mcopy -i "$img" "${work}/second.conf" ::/loader/entries/second+3.conf
            mcopy -i "$img" "${work}/plain.conf" ::/loader/entries/plain.conf
            mcopy -i "$img" "${work}/broken.conf" ::/loader/entries/broken.conf
            head -c 32 /dev/zero > "${work}/seed0"
            mcopy -i "$img" "${work}/seed0" ::/loader/random-seed
            # The name without .conf, as a policy.toml may have it.
            policy "$img" 'version = 1\ndefault_entry = "second"\n'
            # Older OVMF has no random numbers of its own, and LamBoot then passes no seed.
            boot_extra=(-device virtio-rng-pci)
            boot ukientry "$wait_secs" "LB-DONE"
            mcopy -n -i "$img" ::/loader/random-seed "${work}/seed1"
            # A profile started under LamBoot measures as under systemd-boot:
            # nothing in PCR 12 for the first, its number for another.
            sdboot="${SYSTEMD_BOOT:-/usr/lib/systemd/boot/efi/systemd-boot${efi_suffix}.efi}"
            if tpm_ready && [ -r "$sdboot" ]; then
                names=(main rescue)
                for profile in 0 1; do
                    for loader in sd lb; do
                        pimg=$(new_esp "ukipcr${profile}${loader}")
                        mmd -i "$pimg" ::/EFI/Linux ::/loader
                        mcopy -i "$pimg" "${work}/u.efi" ::/EFI/Linux/u.efi
                        if [ "$loader" = sd ]; then
                            mcopy -o -i "$pimg" "$sdboot" "::/EFI/BOOT/${boot_name}"
                            printf 'default *@%s\n' "${names[$profile]}" > "${work}/loader.conf"
                            [ "$profile" = 0 ] || mcopy -i "$pimg" "${work}/loader.conf" ::/loader/loader.conf
                        else
                            policy "$pimg" "version = 1\ndefault_timeout_ms = 1000\ndefault_entry = \"u@${names[$profile]}\"\n"
                        fi
                        boot_code="$tpm_code"
                        tpm_boot "ukipcr${profile}${loader}" "$pimg"
                    done
                    want_lines=$((profile * 2))
                    if has "ukipcr${profile}lb" "lbp${profile} panic=1" \
                        && [ "$(extends "ukipcr${profile}sd" 12 | grep -c .)" = "$want_lines" ] \
                        && same_extends "ukipcr${profile}lb" "ukipcr${profile}sd" 11 12; then
                        ok "uki-entry: profile ${profile} gives PCR 11 and 12 as systemd-boot does"
                    else
                        fail "uki-entry: profile ${profile} measures differently from systemd-boot" "ukipcr${profile}lb"
                    fi
                done
            else
                skip "uki-entry PCR comparison (needs swtpm, TPM firmware and systemd-boot)"
            fi
            if has ukientry "lbp1 panic=1" && has ukientry LB-DONE; then ok "uki-entry: the named profile of the UKI started"
            else fail "uki-entry: expected profile 1 of the UKI to boot" ukientry; fi
            if bli_agrees ukientry; then ok "uki-entry: bootctl knows every entry LamBoot listed, and the one that booted"
            else fail "uki-entry: bootctl and LamBoot disagree on identifiers" ukientry; fi
            if mdir -b -i "$img" ::/loader/entries | grep -q 'second+2-1.conf'; then ok "uki-entry: the entry's own counter took the try"
            else fail "uki-entry: expected second+3.conf to become second+2-1.conf" ukientry; fi
            mcopy -n -i "$img" ::/loader/boot-trust.log "${work}/uki-trust.log" 2>/dev/null || true
            if grep -q uki_extra_skipped "${work}/uki-trust.log" && grep -q random_seed_passed "${work}/uki-trust.log"; then
                ok "uki-entry: the trust log records the extra file left out and the seed"
            else fail "uki-entry: expected uki_extra_skipped and random_seed_passed in the trust log" ukientry; fi
            policy "$img" 'version = 1\n'
            boot_extra=(-device virtio-rng-pci)
            boot_image="$img" boot_vars="${work}/ukientry.vars" boot ukientry2 "$wait_secs" "LB-DONE"
            mcopy -n -i "$img" ::/loader/random-seed "${work}/seed2"
            if has ukientry LB-DEFAULT-SET && has ukientry2 "lbp0 panic=1"; then ok "uki-entry: bootctl set-default chose the next boot"
            else fail "uki-entry: expected plain.conf to boot after bootctl set-default" ukientry2; fi
            if ! cmp -s "${work}/seed0" "${work}/seed1" && ! cmp -s "${work}/seed1" "${work}/seed2" \
                && has ukientry 'RNG=0x'; then ok "uki-entry: the seed file changed at each boot and the kernel found the table"
            else fail "uki-entry: expected a new seed per boot and RNG= in the kernel log" ukientry2; fi
            boot_image="$img" boot ukientry3 "$wait_secs" "LB-DONE"
            if has ukientry3 "lbp0 panic=1"; then ok "uki-entry: the entry with an unknown profile didn't start by itself"
            else fail "uki-entry: expected plain.conf, not the broken entry with the higher version" ukientry3; fi
            # As sdbootutil writes it: the command line is in an add-on. Nothing
            # else here is a kernel, so the menu waits.
            img=$(new_esp ukiaddon)
            mmd -i "$img" ::/loader ::/loader/entries ::/opensuse-tumbleweed
            mcopy -i "$img" "${work}/u.efi" ::/opensuse-tumbleweed/linux.efi
            printf 'title openSUSE Tumbleweed\nuki /opensuse-tumbleweed/linux.efi\nversion 42.6.18\nsort-key opensuse-tumbleweed\nextra /opensuse-tumbleweed/cmdline-0a1b.addon.efi\n' > "${work}/addon.conf"
            mcopy -i "$img" "${work}/addon.conf" ::/loader/entries/opensuse-tumbleweed.conf
            policy "$img" 'version = 1\ndefault_entry = "opensuse-tumbleweed.conf"\ndefault_timeout_ms = 1000\n'
            boot ukiaddon 25 "Command line:"
            mcopy -n -i "$img" ::/loader/boot-trust.log "${work}/addon-trust.log" 2>/dev/null || true
            if ! has ukiaddon "Command line:" && grep -q "Needs an add-on that can't be passed on" "${work}/addon-trust.log"; then
                ok "uki-entry: an entry that needs an add-on didn't start, and the menu held"
            else fail "uki-entry: expected a held menu for the entry with an add-on" ukiaddon; fi
        else
            tail -n 5 "${work}/ukify.log" >&2
            fail "uki-entry: ukify couldn't build a two-profile UKI" ukientry
        fi
    fi
fi

# Its own throwaway key, signed with sbsign alone: firmware checking its db asks
# for no SBAT section, so llvm-objcopy isn't needed.
if want editor-secure-boot; then
    if [ "$arch" != x86_64 ]; then
        echo "n/a: editor-secure-boot (x86_64 only; the aarch64 variables template isn't enrolled)"
    elif [ ! -r "$sb_code" ] || [ ! -r "$sb_vars_template" ] \
        || ! { command -v sbsign && command -v openssl && command -v virt-fw-vars; } >/dev/null 2>&1; then
        skip "editor-secure-boot (needs sbsign, openssl, virt-fw-vars and Secure Boot firmware)"
    else
        key="${work}/edsb.key" crt="${work}/edsb.crt" signed="${work}/edsb-loader.efi"
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=LamBoot CI throwaway db" \
            -keyout "$key" -out "$crt" 2>/dev/null
        sbsign --key "$key" --cert "$crt" --output "$signed" "$efi" >/dev/null 2>&1
        virt-fw-vars --input "$sb_vars_template" --output "${work}/edsb.template" \
            --add-db 6fd1a7a6-8e1e-4d4e-9b5b-4f9f3ad2c1a0 "$crt" --sb >/dev/null 2>&1
        img=$(new_esp edsb)
        mcopy -o -i "$img" "$signed" ::/EFI/BOOT/BOOTX64.EFI
        sbsign --key "$key" --cert "$crt" \
            --output "${work}/vmlinuz.signed" "$kernel" >/dev/null 2>&1
        mcopy -i "$img" "${work}/vmlinuz.signed" ::/vmlinuz
        entry "$img" a.conf "Entry" "console=${console} lbsb panic=0"
        ukify="${UKIFY:-$(command -v ukify || echo /usr/lib/systemd/ukify)}"
        uki_stub="${UKI_STUB:-/usr/lib/systemd/boot/efi/linux${efi_suffix}.efi.stub}"
        have_uki=0
        if [ -r "$uki_stub" ] && [ -r "$ukify" ] && python3 "$ukify" build --linux "$kernel" \
                --stub "$uki_stub" --cmdline "console=${console} lbsbuki panic=0" \
                --secureboot-private-key "$key" \
                --secureboot-certificate "$crt" \
                --output "${work}/edsb.efi" >/dev/null 2>&1; then
            have_uki=1
            mmd -i "$img" ::/EFI/Linux
            mcopy -i "$img" "${work}/edsb.efi" ::/EFI/Linux/u.efi
        fi
        policy "$img" 'version = 1\ndefault_timeout_ms = 0\ndefault_entry = "bls-a"\n'
        boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/edsb.template"
        boot_keys edsboff "$img" "" e 'wait=3'
        if has edsboff 'Secure Boot: active' && has edsboff 'Editing is off under Secure Boot' \
            && ! has edsboff 'e: Edit command line' && ! has edsboff 'Edit kernel command line'; then
            ok "editor-secure-boot: by default there's no editor under Secure Boot"
        else fail "editor-secure-boot: expected no editor under Secure Boot" edsboff; fi
        policy "$img" 'version = 1\ndefault_timeout_ms = 0\ndefault_entry = "bls-a"\n[menu]\neditor = "always"\n'
        boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/edsb.template"
        boot_keys edsbon "$img" "ommand line: console=${console} lbsb" e ' lbedited' '\r'
        if has edsbon "ommand line: console=${console} lbsb panic=0 lbedited\s*$"; then
            ok "editor-secure-boot: editor = \"always\" starts an edited line under Secure Boot"
        else fail "editor-secure-boot: expected the edited line under Secure Boot with editor = always" edsbon; fi
        if [ "$have_uki" = 1 ]; then
            # The UKI is listed after the entry.
            boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="${work}/edsb.template"
            boot_keys edsbuki "$img" "" '\x1b[B' e 'wait=3'
            if has edsbuki "UKI's stub ignores a changed command line" && ! has edsbuki 'Edit kernel command line'; then
                ok "editor-secure-boot: no editor for a UKI under Secure Boot, even with \"always\""
            else fail "editor-secure-boot: expected the UKI's refusal line" edsbuki; fi
        else
            skip "editor-secure-boot UKI case (needs ukify and the EFI stub)"
        fi
    fi
fi

# --- uki-addons ---------------------------------------------------------------
cmdline_has() { grep -q "^LB-CMDLINE .*$2" "${work}/$1.guest"; }
extra_has() { grep -q "^LB-EXTRA /.extra/$2" "${work}/$1.guest"; }
trust_of() { mcopy -n -o -i "$2" ::/loader/boot-trust.log "${work}/$1.trust" 2>/dev/null || : > "${work}/$1.trust"; }
show() { echo "--- $1 guest ---" >&2; cut -c1-160 "${work}/$1.guest" >&2 2>/dev/null || true; grep -a -o '"event":"uki[^}]*' "${work}/$1.trust" 2>/dev/null | cut -c1-200 >&2 || true; }

if want uki-addons; then
    ukify="${UKIFY:-$(command -v ukify || echo /usr/lib/systemd/ukify)}"
    uki_stub="${UKI_STUB:-/usr/lib/systemd/boot/efi/linux${efi_suffix}.efi.stub}"
    addon_stub="${ADDON_STUB:-/usr/lib/systemd/boot/efi/addon${efi_suffix}.efi.stub}"
    sdboot="${SYSTEMD_BOOT:-/usr/lib/systemd/boot/efi/systemd-boot${efi_suffix}.efi}"
    if [ "$arch" != x86_64 ]; then
        echo "n/a: uki-addons (x86_64 only)"
    elif [ ! -r "$uki_stub" ] || [ ! -r "$addon_stub" ] || [ ! -r "$sdboot" ] || [ ! -r "$ukify" ] \
        || [ ! -r "$sb_code" ] || [ ! -r "$sb_vars_template" ] \
        || ! { command -v busybox && command -v cpio && command -v sgdisk && command -v swtpm && command -v swtpm_setup \
            && command -v sbsign && command -v openssl && command -v virt-fw-vars && command -v llvm-objcopy; } >/dev/null 2>&1; then
        skip "uki-addons (needs ukify, the systemd stubs and systemd-boot, busybox, cpio, sgdisk, swtpm, sbsign, openssl, virt-fw-vars, llvm-objcopy and Secure Boot firmware)"
    else
        stub_version=$(grep -a -o 'systemd-stub [0-9][0-9]*' "$uki_stub" | head -n 1 | cut -d' ' -f2)
        echo "uki-addons: stub of systemd ${stub_version}"
        a="${work}/addons" && mkdir -p "$a/keys" "$a/dist/EFI/LamBoot" "$a/target/x86_64-unknown-uefi/release"
        addons_guest "$a/guest.cpio.gz"
        openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=LamBoot CI throwaway db" \
            -keyout "$a/keys/db.key" -out "$a/keys/db.crt" 2>/dev/null
        repo="$(cd "${script_dir}/../.." && pwd)"
        cp "$efi" "$a/target/x86_64-unknown-uefi/release/lambootx64.efi"
        cp "${repo}/packaging/sbat.csv" "$a/dist/sbat.csv"
        (cd "$a" && LAMBOOT_SIGN_KEY="$a/keys/db.key" LAMBOOT_SINGLE_CERT=1 bash "${repo}/tools/sign-lamboot.sh") > "$a/sign.log" 2>&1
        signed="$a/dist/EFI/LamBoot/lambootx64-signed.efi"
        sign() { sbsign --key "$a/keys/db.key" --cert "$a/keys/db.crt" --output "$2" "$1" >/dev/null 2>&1; }
        python3 "$ukify" build --linux "$kernel" --initrd "$a/guest.cpio.gz" --stub "$uki_stub" \
            --cmdline "console=${console} lbuki panic=-1" --output "$a/u.efi" > "$a/ukify.log" 2>&1
        for name in own global entry evil; do
            python3 "$ukify" build --stub "$addon_stub" --cmdline "lb${name}" --output "$a/${name}.addon.efi" >> "$a/ukify.log" 2>&1
        done
        for name in own global entry; do
            sign "$a/${name}.addon.efi" "$a/${name}.signed.addon.efi"
            printf 'cred-%s' "$name" > "$a/${name}.cred"
        done
        sign "$a/u.efi" "$a/u.signed.efi"
        sign "$sdboot" "$a/sdboot.signed.efi"

        # beside IMG UKI OWN GLOBAL: a UKI with its add-on and credential, and
        # the global ones.
        beside() {
            mmd -D s -i "$1" ::/EFI ::/EFI/Linux ::/EFI/Linux/u.efi.extra.d ::/loader ::/loader/addons ::/loader/credentials ::/loader/entries >/dev/null 2>&1 || true
            mcopy -o -i "$1" "$2" ::/EFI/Linux/u.efi
            mcopy -o -i "$1" "$3" ::/EFI/Linux/u.efi.extra.d/own.addon.efi
            mcopy -o -i "$1" "$a/own.cred" ::/EFI/Linux/u.efi.extra.d/own.cred
            mcopy -o -i "$1" "$4" ::/loader/addons/global.addon.efi
            mcopy -o -i "$1" "$a/global.cred" ::/loader/credentials/global.cred
        }
        sd_esp() {
            local img; img=$(new_esp "$1")
            mcopy -o -i "$img" "$2" ::/EFI/BOOT/BOOTX64.EFI
            printf '%s\n' "$img"
        }
        all_reached() {
            cmdline_has "$1" lbuki && cmdline_has "$1" lbown && cmdline_has "$1" lbglobal \
                && extra_has "$1" 'credentials/own.cred cred-own' && extra_has "$1" 'global_credentials/global.cred cred-global'
        }

        # Secure Boot off.
        img=$(sd_esp ua-sd "$sdboot")
        beside "$img" "$a/u.efi" "$a/own.addon.efi" "$a/global.addon.efi"
        boot_code="$tpm_code"
        tpm_boot ua-sd "$img"
        if all_reached ua-sd; then ok "uki-addons: under systemd-boot the add-ons and credentials reach the system"
        else show ua-sd; fail "uki-addons: the systemd-boot control didn't get its add-ons" ua-sd; fi
        for route in always never; do
            img=$(new_esp "ua-${route}")
            beside "$img" "$a/u.efi" "$a/own.addon.efi" "$a/global.addon.efi"
            policy "$img" "version = 1\ndefault_timeout_ms = 1000\n[loader]\nnative_pe = \"${route}\"\n"
            boot_code="$tpm_code"
            tpm_boot "ua-${route}" "$img"
            trust_of "ua-${route}" "$img"
            if all_reached "ua-${route}" && grep -q 'uki_companions.*own.addon.efi' "${work}/ua-${route}.trust"; then
                ok "uki-addons (${route}): the add-ons and credentials reach the system, and the trust log lists them"
            else show "ua-${route}"; fail "uki-addons (${route}): expected lbown, lbglobal and both credentials" "ua-${route}"; fi
            # LamBoot passes the UKI nothing, as systemd-boot does, so the stub
            # measures the same in all three.
            if same_extends "ua-${route}" ua-sd 11 12 13; then
                ok "uki-addons (${route}): PCR 11, 12 and 13 match systemd-boot"
            else
                fail "uki-addons (${route}): PCR 11, 12 or 13 differ from systemd-boot's" "ua-${route}"
            fi
            for n in 4 11 12 13; do echo "    pcr$n ${route}: $(extends "ua-${route}" $n | wc -l) extends, sd-boot: $(extends ua-sd $n | wc -l)"; done
        done

        # The `extra` key, on the ESP.
        extra_entry() {
            mmd -D s -i "$1" ::/EFI/Linux ::/loader ::/loader/entries ::/x >/dev/null 2>&1 || true
            mcopy -o -i "$1" "$2" ::/x/u.efi
            mcopy -o -i "$1" "$3" ::/x/entry.addon.efi
            mcopy -o -i "$1" "$a/entry.cred" ::/x/entry.cred
            printf 'title Extra\nuki /x/u.efi\nextra /x/entry.addon.efi\nextra /x/entry.cred\nextra /x/none.cred\n' > "$a/x.conf"
            mcopy -o -i "$1" "$a/x.conf" ::/loader/entries/x.conf
        }
        entry_reached() { cmdline_has "$1" lbentry && extra_has "$1" 'credentials/entry.cred cred-entry'; }
        if [ "$stub_version" -ge 263 ]; then
            img=$(sd_esp ux-sd "$sdboot")
            extra_entry "$img" "$a/u.efi" "$a/entry.addon.efi"
            boot_code="$tpm_code"
            tpm_boot ux-sd "$img"
            if entry_reached ux-sd; then ok "uki-addons: under systemd-boot an entry's extra add-on and credential reach the system"
            else show ux-sd; fail "uki-addons: the systemd-boot control didn't get the extra files" ux-sd; fi
        fi
        for route in always never; do
            img=$(new_esp "ux-${route}")
            extra_entry "$img" "$a/u.efi" "$a/entry.addon.efi"
            policy "$img" "version = 1\ndefault_timeout_ms = 1000\ndefault_entry = \"x.conf\"\n[loader]\nnative_pe = \"${route}\"\n"
            if [ "$stub_version" -ge 263 ]; then
                boot_code="$tpm_code"
                tpm_boot "ux-${route}" "$img"
                trust_of "ux-${route}" "$img"
                if entry_reached "ux-${route}"; then ok "uki-addons (${route}): the entry's extra add-on and credential reach the system"
                else show "ux-${route}"; fail "uki-addons (${route}): expected lbentry and entry.cred" "ux-${route}"; fi
                if same_extends "ux-${route}" ux-sd 11 12 13; then
                    ok "uki-addons (${route}): PCR 11, 12 and 13 match systemd-boot for the extra files"
                else
                    fail "uki-addons (${route}): the extra files measure differently from systemd-boot" "ux-${route}"
                fi
            else
                boot "ux-${route}" 25 "LB-DONE"
                trust_of "ux-${route}" "${work}/ux-${route}.img"
                if ! has "ux-${route}" LB-CMDLINE && grep -q "Needs an add-on that can't be passed on" "${work}/ux-${route}.trust"; then
                    ok "uki-addons (${route}): with a stub older than 263 the entry with an add-on stays refused"
                else fail "uki-addons (${route}): expected the entry to be refused" "ux-${route}"; fi
            fi
        done

        # A UKI on another volume than the ESP: a FAT XBOOTLDR partition.
        esp=$(new_esp ux2esp)
        dd if=/dev/zero of="$a/boot.fat" bs=1M count=96 status=none
        mkfs.vfat -n BOOT "$a/boot.fat" >/dev/null
        beside "$a/boot.fat" "$a/u.efi" "$a/own.addon.efi" "$a/global.addon.efi"
        printf 'title Elsewhere\nuki /EFI/Linux/u.efi\n' > "$a/y.conf"
        mcopy -i "$a/boot.fat" "$a/y.conf" ::/loader/entries/y.conf
        policy "$esp" 'version = 1\ndefault_timeout_ms = 1000\ndefault_entry = "y.conf"\n'
        disk="$a/two.img"
        truncate -s 200M "$disk"
        sgdisk -n 1:2048:+96M -t 1:ef00 -n 2:0:+96M -t 2:ea00 "$disk" >/dev/null
        dd if="$esp" of="$disk" bs=512 seek=2048 conv=notrunc status=none
        dd if="$a/boot.fat" of="$disk" bs=512 seek="$(sgdisk -i 2 "$disk" | awk '/First sector/ { print $3 }')" conv=notrunc status=none
        for route in always never; do
            policy "$esp" "version = 1\ndefault_timeout_ms = 1000\ndefault_entry = \"y.conf\"\n[loader]\nnative_pe = \"${route}\"\n"
            dd if="$esp" of="$disk" bs=512 seek=2048 conv=notrunc status=none
            boot_code="$tpm_code"
            tpm_boot "u2-${route}" "$disk"
            if all_reached "u2-${route}"; then ok "uki-addons (${route}): a UKI on XBOOTLDR gets the files beside it there"
            else show "u2-${route}"; fail "uki-addons (${route}): expected the XBOOTLDR volume's add-ons and credentials" "u2-${route}"; fi
        done

        # Secure Boot: unsigned add-ons change nothing.
        virt-fw-vars --input "$sb_vars_template" --output "$a/db.vars" \
            --add-db 6fd1a7a6-8e1e-4d4e-9b5b-4f9f3ad2c1a0 "$a/keys/db.crt" --sb >/dev/null 2>&1
        sb_reached() {
            cmdline_has "$1" lbuki && cmdline_has "$1" lbown && ! cmdline_has "$1" lbglobal && ! cmdline_has "$1" lbevil \
                && extra_has "$1" 'credentials/own.cred cred-own'
        }
        sb_boot() {
            boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="$2"
            tpm_boot "$1" "$3"
            trust_of "$1" "$3"
        }
        img=$(sd_esp us-sd "$a/sdboot.signed.efi")
        beside "$img" "$a/u.signed.efi" "$a/own.signed.addon.efi" "$a/evil.addon.efi"
        sb_boot us-sd "$a/db.vars" "$img"
        if sb_reached us-sd; then ok "uki-addons: under Secure Boot and systemd-boot the signed add-on applies, the unsigned one doesn't"
        else show us-sd; fail "uki-addons: the Secure Boot control with systemd-boot failed" us-sd; fi
        img=$(new_esp us-own)
        mcopy -o -i "$img" "$signed" ::/EFI/BOOT/BOOTX64.EFI
        beside "$img" "$a/u.signed.efi" "$a/own.signed.addon.efi" "$a/evil.addon.efi"
        policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
        sb_boot us-own "$a/db.vars" "$img"
        if sb_reached us-own; then ok "uki-addons (own keys): the signed add-on applies and the unsigned one changes nothing"
        else show us-own; fail "uki-addons (own keys): expected lbown and no lbevil" us-own; fi
        if [ "$(extends us-own 11)" = "$(extends us-sd 11)" ] && [ "$(extends us-own 12)" = "$(extends us-sd 12)" ] \
            && [ "$(extends us-own 13)" = "$(extends us-sd 13)" ]; then
            ok "uki-addons (own keys): PCR 11, 12 and 13 are what systemd-boot gives"
        else
            for n in 11 12 13; do echo "PCR $n sd: $(extends us-sd $n | cut -c1-12 | tr '\n' ' ') ours: $(extends us-own $n | cut -c1-12 | tr '\n' ' ')" >&2; done
            fail "uki-addons (own keys): PCR 11, 12 or 13 differ from systemd-boot's" us-own
        fi
        for n in 4 11 12 13; do echo "    pcr$n own keys: $(extends us-own $n | wc -l) extends, sd-boot: $(extends us-sd $n | wc -l)"; done

        # refused NAME VARS LOADER...: an entry whose extra add-on isn't signed.
        refused() {
            local name="$1" vars="$2" img="$3"
            extra_entry "$img" "$a/u.signed.efi" "$a/evil.addon.efi"
            policy "$img" 'version = 1\ndefault_timeout_ms = 1000\ndefault_entry = "x.conf"\n'
            boot_code="$sb_code" boot_extra=("${strict_machine[@]}") boot_vars="$vars"
            boot_image="$img" boot "$name" 30 "LB-DONE"
            trust_of "$name" "$img"
            if ! has "$name" 'LB-CMDLINE .*lbevil' && grep -q 'uki_entry_refused' "${work}/${name}.trust"; then
                ok "uki-addons (${name}): an entry with an unsigned extra add-on is refused under Secure Boot"
            else fail "uki-addons (${name}): expected the unsigned add-on's entry to be refused" "$name"; fi
        }
        if [ "$stub_version" -ge 263 ]; then
            img=$(new_esp ur-own)
            mcopy -o -i "$img" "$signed" ::/EFI/BOOT/BOOTX64.EFI
            refused ur-own "$a/db.vars" "$img"
            img=$(new_esp ux-own)
            mcopy -o -i "$img" "$signed" ::/EFI/BOOT/BOOTX64.EFI
            extra_entry "$img" "$a/u.signed.efi" "$a/entry.signed.addon.efi"
            policy "$img" 'version = 1\ndefault_timeout_ms = 1000\ndefault_entry = "x.conf"\n'
            sb_boot ux-own "$a/db.vars" "$img"
            if entry_reached ux-own; then ok "uki-addons (own keys): a signed extra add-on reaches the system"
            else show ux-own; fail "uki-addons (own keys): expected the signed extra add-on" ux-own; fi
        fi

        for shim in "${SHIM:-/usr/lib/shim/shimx64.efi.signed}" "${OLD_SHIM:-}"; do
            [ -n "$shim" ] || continue
            run=shim; [ "$shim" != "${OLD_SHIM:-}" ] || run=oldshim
            [ -r "$shim" ] || { skip "uki-addons under ${run} (no shim at ${shim})"; continue; }
            virt-fw-vars --input "$sb_vars_template" --output "$a/mok.vars" \
                --add-mok 6fd1a7a6-8e1e-4d4e-9b5b-4f9f3ad2c1a0 "$a/keys/db.crt" --sb >/dev/null 2>&1
            img=$(new_esp "ua-${run}")
            mcopy -o -i "$img" "$shim" ::/EFI/BOOT/BOOTX64.EFI
            mcopy -i "$img" "$signed" ::/EFI/BOOT/grubx64.efi
            beside "$img" "$a/u.signed.efi" "$a/own.signed.addon.efi" "$a/evil.addon.efi"
            policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
            sb_boot "ua-${run}" "$a/mok.vars" "$img"
            # Shim 16 loads the image itself, an older one leaves that to LamBoot.
            loaded=image_loaded_firmware
            [ "$run" = shim ] || loaded=image_loaded_native
            if sb_reached "ua-${run}" && grep -q "$loaded" "${work}/ua-${run}.trust"; then
                ok "uki-addons (${run}, ${loaded}): the MOK-signed add-on applies and the unsigned one changes nothing"
            else show "ua-${run}"; fail "uki-addons (${run}): expected lbown, no lbevil and ${loaded}" "ua-${run}"; fi
            if [ "$stub_version" -ge 263 ]; then
                img=$(new_esp "ur-${run}")
                mcopy -o -i "$img" "$shim" ::/EFI/BOOT/BOOTX64.EFI
                mcopy -i "$img" "$signed" ::/EFI/BOOT/grubx64.efi
                refused "ur-${run}" "$a/mok.vars" "$img"
                img=$(new_esp "ux-${run}")
                mcopy -o -i "$img" "$shim" ::/EFI/BOOT/BOOTX64.EFI
                mcopy -i "$img" "$signed" ::/EFI/BOOT/grubx64.efi
                extra_entry "$img" "$a/u.signed.efi" "$a/entry.signed.addon.efi"
                policy "$img" 'version = 1\ndefault_timeout_ms = 1000\ndefault_entry = "x.conf"\n'
                sb_boot "ux-${run}" "$a/mok.vars" "$img"
                if entry_reached "ux-${run}"; then ok "uki-addons (${run}): a MOK-signed extra add-on reaches the system"
                else show "ux-${run}"; fail "uki-addons (${run}): expected the signed extra add-on" "ux-${run}"; fi
            fi
        done
    fi
fi

# --- screen, Boot Loader Interface and driver measurement ----------------------
# test-efi/ is a program OVMF starts first: It adds what OVMF doesn't have and
# then starts LamBoot from /EFI/LamBoot.

# test_efi OUT [ARGS]: build the test program, with test-efi/build.py's arguments.
test_efi() { local out="$1"; shift; python3 -I "${script_dir}/test-efi/build.py" "$out" "$@"; }

# test_efi_ready SCENARIO NEEDS...: whether it can run, saying why when not.
test_efi_ready() {
    local name="$1" tool
    shift
    if [ "$arch" != x86_64 ]; then echo "n/a: ${name} (x86_64 only; the test program is x86 code)"; return 1; fi
    for tool in gcc python3 busybox cpio "$@"; do
        command -v "$tool" >/dev/null 2>&1 || { skip "${name} (needs ${tool})"; return 1; }
    done
}

# behind IMG PROGRAM: PROGRAM is started by the firmware, and starts LamBoot.
behind() {
    mcopy -o -i "$1" "$2" "::/EFI/BOOT/${boot_name}"
    mcopy -o -i "$1" "$efi" ::/EFI/LamBoot/lambootx64.efi
}

# vars_guest OUT: an initrd that prints the Boot Loader Interface's variables
# and the SMBIOS structure table.
vars_guest() {
    local root="${work}/vars-root"
    mkdir -p "$root"/{bin,proc,sys,dev,lib}
    cp "$(command -v busybox)" "$root/bin/busybox"
    guest_modules "$root" efivarfs || skip "the guest that prints the variables (no efivarfs module)"
    cat > "$root/init" <<'INIT'
#!/bin/busybox sh
/bin/busybox --install -s /bin
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev
while read -r module; do insmod "$module"; done < /modules
mount -t efivarfs efivarfs /sys/firmware/efi/efivars
sleep 2
cd /sys/firmware/efi/efivars
loader=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
[ -e LoaderFeatures-$loader ] && echo "LB-FEATURES $(dd if=LoaderFeatures-$loader bs=1 skip=4 2>/dev/null | od -An -tx1)"
for n in LoaderKeyboardLayout LoaderPcrSMBIOS LoaderSysFailReason LoaderEntrySelected; do
    [ -e $n-$loader ] && echo "LB-VAR $n=$(tail -c +5 $n-$loader | tr -d '\000')"
done
base64 /sys/firmware/dmi/tables/DMI | while read -r line; do echo "LB-DMI $line"; done
echo LB-DONE
poweroff -f
INIT
    chmod +x "$root/init"
    (cd "$root" && find . | cpio -o -H newc --quiet | gzip) > "$1"
}

# guest_entry IMG FILE TITLE WORD: an entry for the kernel with that initrd.
guest_entry() {
    mdir -i "$1" ::/loader >/dev/null 2>&1 || mmd -i "$1" ::/loader ::/loader/entries
    mdir -i "$1" ::/vmlinuz >/dev/null 2>&1 || mcopy -i "$1" "$kernel" ::/vmlinuz
    [ -r "${work}/vars.cpio.gz" ] || vars_guest "${work}/vars.cpio.gz"
    mdir -i "$1" ::/vars.img >/dev/null 2>&1 || mcopy -i "$1" "${work}/vars.cpio.gz" ::/vars.img
    printf 'title %s\nversion 1\nlinux /vmlinuz\ninitrd /vars.img\noptions console=%s %s quiet panic=0\n' \
        "$3" "$console" "$4" > "${work}/guest.conf"
    mcopy -o -i "$1" "${work}/guest.conf" "::/loader/entries/$2"
}

# guest_boot NAME IMG: boot it and keep the guest's lines in NAME.guest.
guest_boot() {
    boot_image="$2" boot "$1" "$wait_secs" "LB-DONE"
    grep -a '^LB-' "${work}/$1.serial" | tr -d '\r' > "${work}/$1.guest" || true
}
guest_var() { grep -q "^LB-VAR $2=$3\$" "${work}/$1.guest"; }
# feature NAME BIT: whether that bit of LoaderFeatures is set.
feature() {
    local hex
    hex=$(awk '$1 == "LB-FEATURES" { for (i = 9; i > 1; i--) printf "%s", $i }' "${work}/$1.guest")
    [ -n "$hex" ] && [ $(( (16#$hex >> $2) & 1 )) -eq 1 ]
}

if want screen-keep && test_efi_ready screen-keep; then
    test_efi "${work}/edid.efi" -DEDID_WIDTH=1280 -DEDID_HEIGHT=1024
    img=$(new_esp screenkeep)
    behind "$img" "${work}/edid.efi"
    entry "$img" a.conf "Entry" "console=${console} lbscreen panic=0"
    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
    boot_extra=(-device VGA)
    boot screenkeep "$wait_secs" 'efifb: mode is'
    mcopy -n -i "$img" ::/loader/boot-trust.log "${work}/screenkeep.trust" 2>/dev/null || true
    if has screenkeep 'LBTEST: EDID installed' && has screenkeep 'efifb: mode is ' \
        && ! has screenkeep 'efifb: mode is 1280x1024x' && ! grep -q screen_resolution "${work}/screenkeep.trust"; then
        ok "screen-keep: by default the mode stays, though the display prefers another"
    else fail "screen-keep: expected the firmware's own mode and no word about the resolution" screenkeep; fi
fi

if want screen-native && test_efi_ready screen-native; then
    test_efi "${work}/edid.efi" -DEDID_WIDTH=1280 -DEDID_HEIGHT=1024
    img=$(new_esp screennative)
    behind "$img" "${work}/edid.efi"
    entry "$img" a.conf "Entry" "console=${console} lbscreen panic=0"
    policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n[menu]\nconsole_mode = "native"\n'
    boot_extra=(-device VGA)
    boot screennative "$wait_secs" 'efifb: mode is'
    mcopy -n -i "$img" ::/loader/boot-trust.log "${work}/screennative.trust" 2>/dev/null || true
    if has screennative 'efifb: mode is 1280x1024x' && ! has screennative 'Screen resolution not restored' \
        && grep -q 'screen_resolution_native.*1280x1024' "${work}/screennative.trust"; then
        ok "screen-native: the kernel got the display's 1280x1024"
    else fail "screen-native: expected the kernel's framebuffer at 1280x1024" screennative; fi
fi

if want bli-variables && test_efi_ready bli-variables; then
    if ! tpm_ready; then skip "bli-variables (needs swtpm and TPM firmware)"
    else
        test_efi "${work}/keymap.efi" -DKEYBOARD_LAYOUT
        smbios=(-smbios 'type=2,manufacturer=LamBoot,product=CI-board' -smbios 'type=11,value=lbci-oem-string')
        for run in on off; do
            img=$(new_esp "bli-${run}")
            behind "$img" "${work}/keymap.efi"
            guest_entry "$img" a.conf "Entry" lbbli
            if [ "$run" = on ]; then policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
            else policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n[security]\nmeasured_boot = false\n'; fi
            boot_code="$tpm_code" boot_extra=("${smbios[@]}")
            tpm_boot "bli-${run}" "$img"
            # 3 when the digests of the guest's types 1, 2 and 11 are in PCR 1,
            # in that order and as systemd-boot takes them; 0 when none is.
            python3 -I - "${work}/bli-${run}.guest" "${work}/bli-${run}.extends" > "${work}/bli-${run}.smbios" <<'PYEOF' || true
import base64, hashlib, sys
table = base64.b64decode("".join(l.split()[1] for l in open(sys.argv[1]) if l.startswith("LB-DMI ")))
pcr1 = [l.split()[2] for l in open(sys.argv[2]) if l.startswith("extend 1 ")]
wanted, at, kinds = [], 0, []
while at + 4 <= len(table) and table[at] != 127:
    end = table.index(b"\0\0", at + table[at + 1]) + 2
    structure = bytearray(table[at:end])
    if table[at] in (1, 2, 11):
        if table[at] == 1:
            structure[0x18] = 0
        wanted.append(hashlib.sha256(structure).hexdigest())
        kinds.append(table[at])
    at = end
assert {1, 2, 11} <= set(kinds), kinds
found = [d for d in pcr1 if d in wanted]
print(len(found) if found in ([], wanted) else "wrong")
PYEOF
        done
        if feature bli-on 22 && feature bli-on 20 && guest_var bli-on LoaderKeyboardLayout de-DE; then
            ok "bli-variables: the factory reset feature, and the firmware's keyboard layout"
        else fail "bli-variables: expected bits 20 and 22 and LoaderKeyboardLayout=de-DE" bli-on; fi
        count=$(cat "${work}/bli-on.smbios")
        if feature bli-on 21 && guest_var bli-on LoaderPcrSMBIOS 1 && [ "${count:-0}" -ge 3 ] 2>/dev/null; then
            ok "bli-variables: SMBIOS types 1, 2 and 11 are in PCR 1 (${count} events), and LoaderPcrSMBIOS says so"
        else fail "bli-variables: expected the SMBIOS digests in PCR 1 and LoaderPcrSMBIOS" bli-on; fi
        if grep -q '^LB-FEATURES' "${work}/bli-off.guest" && ! feature bli-off 21 \
            && ! grep -q 'LoaderPcrSMBIOS' "${work}/bli-off.guest" && [ "$(cat "${work}/bli-off.smbios")" = 0 ]; then
            ok "bli-variables: measured_boot = false leaves SMBIOS out of PCR 1"
        else fail "bli-variables: expected no SMBIOS measurement with measured_boot = false" bli-off; fi
        img=$(new_esp bli-plain)
        guest_entry "$img" a.conf "Entry" lbbli
        policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
        guest_boot bli-plain "$img"
        if grep -q '^LB-FEATURES' "${work}/bli-plain.guest" && ! feature bli-plain 20 \
            && ! grep -q 'LoaderKeyboardLayout' "${work}/bli-plain.guest"; then
            ok "bli-variables: firmware without a keyboard layout claims none"
        else fail "bli-variables: expected no keyboard layout feature on OVMF alone" bli-plain; fi
    fi
fi

# answer_reset: what's typed at the factory reset question, then time to act.
answer_reset() {
    serial_keys "$answer" wait=2
    local waited=0
    while [ "$answer" = n ] && [ "$waited" -lt $((20 * slow)) ] && ! has "$1" LB-DONE; do sleep 1; waited=$((waited + 1)); done
}

systemd_guid=8cf2644b-4b0b-428f-9387-6d876050dc67
# utf16 TEXT: it as a variable's data in hex, with its NUL.
utf16() { python3 -I -c 'import sys; print((sys.argv[1] + "\0").encode("utf-16-le").hex())' "$1"; }
# stored VARS: the names in a variable store.
stored() {
    virt-fw-vars --input "$1" --output-json "${work}/stored.json" >/dev/null 2>&1
    python3 -I -c 'import json, sys
for v in json.load(open(sys.argv[1]))["variables"]:
    print(v["name"])' "${work}/stored.json"
}

if want factory-reset && test_efi_ready factory-reset virt-fw-vars; then
    preset_vars "${work}/reset.template" \
        "LoaderFactoryResetVariables ${loader_guid} $(utf16 1)" \
        "LoaderEntryDefault ${loader_guid} $(utf16 b.conf)" \
        "LbCiSystemdVariable ${systemd_guid} $(utf16 1)" \
        "FactoryResetRequest ${systemd_guid} $(utf16 1)"
    for answer in y n; do
        img=$(new_esp "reset-${answer}")
        guest_entry "$img" a.conf "Entry A" lbra
        guest_entry "$img" b.conf "Entry B" lbrb
        policy "$img" 'version = 1\ndefault_timeout_ms = 1000\ndefault_entry = "a.conf"\n'
        boot_image="$img" boot_vars="${work}/reset.template" boot_serial="${work}/serial.sock" \
            boot_during=answer_reset boot "reset-${answer}" $((wait_secs + 20 * slow)) 'Erase these EFI variables'
        stored "${work}/reset-${answer}.vars" > "${work}/reset-${answer}.names"
        grep -a '^LB-' "${work}/reset-${answer}.serial" | tr -d '\r' > "${work}/reset-${answer}.guest" || true
        mcopy -n -i "$img" ::/loader/boot-trust.log "${work}/reset-${answer}.trust" 2>/dev/null || true
    done
    if grep -q factory_reset_erased "${work}/reset-y.trust" \
        && ! grep -Eqx 'LoaderFactoryResetVariables|LoaderEntryDefault|LbCiSystemdVariable' "${work}/reset-y.names" \
        && grep -qx FactoryResetRequest "${work}/reset-y.names" && has reset-y 'Cold reboot requested'; then
        ok "factory-reset: y erased the loader's and systemd's variables, kept FactoryResetRequest and restarted"
    else fail "factory-reset: expected the variables erased and a restart after y" reset-y; fi
    if grep -q factory_reset_declined "${work}/reset-n.trust" \
        && ! grep -qx LoaderFactoryResetVariables "${work}/reset-n.names" \
        && [ "$(grep -Ecx 'LoaderEntryDefault|LbCiSystemdVariable|FactoryResetRequest' "${work}/reset-n.names")" = 3 ] \
        && guest_var reset-n LoaderEntrySelected b.conf; then
        ok "factory-reset: n kept every variable, dropped the request and started the stored default"
    else fail "factory-reset: expected the variables kept and the boot to go on after n" reset-n; fi
fi

if want sysfail && test_efi_ready sysfail virt-fw-vars; then
    test_efi "${work}/esrt.efi" -DESRT_FAILED
    test_efi "${work}/plain.efi"
    preset_vars "${work}/sysfail.template" "LoaderEntrySysFail ${loader_guid} $(utf16 b.conf)"
    for run in esrt plain; do
        img=$(new_esp "sysfail-${run}")
        behind "$img" "${work}/${run}.efi"
        guest_entry "$img" a.conf "Entry A" lbsfa
        guest_entry "$img" b.conf "Entry B" lbsfb
        policy "$img" 'version = 1\ndefault_timeout_ms = 1000\ndefault_entry = "a.conf"\n'
        boot_vars="${work}/sysfail.template"
        guest_boot "sysfail-${run}" "$img"
    done
    if has sysfail-esrt 'LBTEST: ESRT installed' && guest_var sysfail-esrt LoaderEntrySelected b.conf \
        && guest_var sysfail-esrt LoaderSysFailReason firmware-updare-failure; then
        ok "sysfail: after a failed firmware update LoaderEntrySysFail started, and LoaderSysFailReason says why"
    else fail "sysfail: expected b.conf and LoaderSysFailReason after a failed update" sysfail-esrt; fi
    if guest_var sysfail-plain LoaderEntrySelected a.conf && ! grep -q LoaderSysFailReason "${work}/sysfail-plain.guest"; then
        ok "sysfail: without a failure the entry isn't used"
    else fail "sysfail: expected a.conf and no LoaderSysFailReason" sysfail-plain; fi
fi

if want pcr-driver && test_efi_ready pcr-driver; then
    if ! tpm_ready; then skip "pcr-driver (needs swtpm and TPM firmware)"
    else
        test_efi "${work}/driver.efi" --driver
        for run in without with; do
            img=$(new_esp "drv-${run}")
            guest_entry "$img" a.conf "Entry" lbdrv
            policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n'
            if [ "$run" = with ]; then
                mmd -i "$img" ::/EFI/LamBoot/drivers
                mcopy -i "$img" "${work}/driver.efi" ::/EFI/LamBoot/drivers/lbtest_x64.efi
            fi
            boot_code="$tpm_code"
            tpm_boot "drv-${run}" "$img"
        done
        added=$(comm -13 <(extends drv-without 2 | sort) <(extends drv-with 2 | sort) | grep -c . || true)
        if has drv-with 'Driver loaded successfully: lbtest_x64.efi' && [ "$added" = 1 ] \
            && [ -n "$(extends drv-with 4)" ] && same_extends drv-with drv-without 4; then
            ok "pcr-driver: the driver added one event to PCR 2 and none to PCR 4"
        else fail "pcr-driver: expected the driver in PCR 2 only (PCR 2 events added: ${added})" drv-with; fi
    fi
fi

exit "$failed"

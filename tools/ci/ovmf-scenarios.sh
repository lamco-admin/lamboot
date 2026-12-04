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
#
# Secure Boot is off throughout, no key is pressed, and nothing needs root.
# Uses KVM when /dev/kvm is usable and plain emulation otherwise.
set -euo pipefail
# mkfs.vfat lives in sbin, which a plain user PATH often lacks.
PATH="$PATH:/usr/sbin:/sbin"

efi="${1:?usage: $0 PATH/TO/lambootx64.efi PATH/TO/vmlinuz}"
kernel="${2:?usage: $0 PATH/TO/lambootx64.efi PATH/TO/vmlinuz}"
case "$(basename "$efi")" in
    *aa64*)
        arch=aarch64 boot_name=BOOTAA64.EFI console=ttyAMA0
        # The arm64 stub carries on without an initrd it was told to load, but
        # gives up on a device tree it can't read.
        refuse='dtb=\nope.dtb'
        qemu="${QEMU_BIN:-qemu-system-aarch64}"
        code="${FW_CODE:-/usr/share/AAVMF/AAVMF_CODE.no-secboot.fd}"
        vars_template="${FW_VARS:-/usr/share/AAVMF/AAVMF_VARS.fd}"
        machine=(-machine virt -cpu cortex-a57)
        ;;
    *)
        arch=x86_64 boot_name=BOOTX64.EFI console=ttyS0
        refuse='initrd=\nope.img'
        qemu="${QEMU_BIN:-qemu-system-x86_64}"
        code="${FW_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}"
        vars_template="${FW_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}"
        machine=(-machine q35 -vga none)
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

work=$(mktemp -d "${TMPDIR:-/var/tmp}/lamboot-scenarios.XXXXXX")
# KEEP_WORK=1 leaves the images and serial logs behind and says where.
if [ -n "${KEEP_WORK:-}" ]; then echo "work directory: $work"; else trap 'rm -rf "$work"' EXIT; fi
failed=0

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

# boot NAME [SECONDS]: run the image; the serial log is ${work}/NAME.serial.
boot() {
    local name="$1" secs="${2:-$wait_secs}"
    cp "$vars_template" "${work}/${name}.vars"
    timeout "$secs" "$qemu" "${machine[@]}" "${accel[@]}" -m 1024 \
        -drive if=pflash,format=raw,readonly=on,file="$code" \
        -drive if=pflash,format=raw,file="${work}/${name}.vars" \
        -drive format=raw,file="${work}/${name}.img" \
        -net none -display none -monitor none -no-reboot \
        -serial file:"${work}/${name}.serial" </dev/null >/dev/null 2>&1 || true
}

ok()   { echo "ok: $1"; }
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
img=$(new_esp trap)
entry "$img" z-bad.conf "Bad entry" "console=${console} lbbad ${refuse}"
entry "$img" a-good.conf "Good entry" "console=${console} lbgood panic=0"
policy "$img" 'version = 1\n'
boot trap
if has trap 'Found 2 boot entries'; then ok "shared-kernel: both entries on one kernel are listed"
else fail "shared-kernel: expected two boot entries" trap; fi
# x86_64 prints "Command line:", arm64 only "Kernel command line:".
if has trap "'Bad entry' failed to start" && has trap "ommand line: console=${console} lbgood"; then
    ok "exit-trap: the failing entry came back and the other one started"
else fail "exit-trap: expected the bad entry to fail and the good one to start" trap; fi

# --- sb-required --------------------------------------------------------------
img=$(new_esp sbreq)
entry "$img" a.conf "Entry" "console=${console} panic=0"
policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n[security]\nsecure_boot_required = true\n'
boot sbreq $((25 * slow))
if has sbreq 'secure_boot_required' && ! has sbreq 'Linux version'; then
    ok "sb-required: the menu is held and no kernel starts"
else fail "sb-required: expected a held menu and no kernel" sbreq; fi

# --- no-loader-dir ------------------------------------------------------------
img=$(new_esp noloader)
boot noloader $((20 * slow))
if mcopy -n -i "$img" ::/loader/boot-trust.log "${work}/noloader.trust" 2>/dev/null \
    && grep -q '"event":"boot_start"' "${work}/noloader.trust" \
    && ! has noloader 'trust-log append failed'; then
    ok "no-loader-dir: the trust log is written"
else fail "no-loader-dir: expected /loader/boot-trust.log on the ESP" noloader; fi

# --- iso-file -----------------------------------------------------------------
if command -v xorriso >/dev/null 2>&1; then
    mkdir -p "${work}/tree/casper" "${work}/ird"
    cp "$kernel" "${work}/tree/casper/vmlinuz"
    (cd "${work}/ird" && echo marker > lamboot-test && find . | cpio -o -H newc 2>/dev/null | gzip > "${work}/tree/casper/initrd")
    xorriso -as mkisofs -quiet -V LBTESTISO -o "${work}/test.iso" "${work}/tree" 2>/dev/null
    img=$(new_esp iso)
    mmd -i "$img" ::/isos
    mcopy -i "$img" "${work}/test.iso" ::/isos/test.iso
    policy "$img" 'version = 1\n[boot-from-iso]\nenabled = true\n'
    boot iso
    if has iso 'ISO Path A resolved' && has iso 'image_loaded_native' && ! has iso 'trust-log append failed'; then
        ok "iso-file: the ISO's kernel is loaded and the ESP stays writable"
    else fail "iso-file: expected the ISO kernel loaded and no failed trust-log write" iso; fi
else
    echo "skip: iso-file (xorriso not installed)"
fi

exit "$failed"

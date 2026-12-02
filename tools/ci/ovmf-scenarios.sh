#!/usr/bin/env bash
# Boot LamBoot in OVMF through a handful of scripted situations and check what
# it did from its serial log and what it left on the ESP.
#
# usage: tools/ci/ovmf-scenarios.sh PATH/TO/lambootx64.efi PATH/TO/vmlinuz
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

efi="${1:?usage: $0 PATH/TO/lambootx64.efi PATH/TO/vmlinuz}"
kernel="${2:?usage: $0 PATH/TO/lambootx64.efi PATH/TO/vmlinuz}"
code=/usr/share/OVMF/OVMF_CODE_4M.fd
vars_template=/usr/share/OVMF/OVMF_VARS_4M.fd
[ -r "$code" ] && [ -r "$vars_template" ] || { echo "OVMF not found under /usr/share/OVMF" >&2; exit 2; }
[ -r "$efi" ] || { echo "no such binary: $efi" >&2; exit 2; }
[ -r "$kernel" ] || { echo "kernel not readable: $kernel" >&2; exit 2; }

accel=()
wait_secs=90
if [ -w /dev/kvm ]; then
    accel=(-enable-kvm -cpu host)
    wait_secs=40
fi

work=$(mktemp -d "${TMPDIR:-/var/tmp}/lamboot-scenarios.XXXXXX")
trap 'rm -rf "$work"' EXIT
failed=0

# new_esp NAME: an ESP image with LamBoot as the removable-media loader.
new_esp() {
    local img="${work}/$1.img"
    dd if=/dev/zero of="$img" bs=1M count=96 status=none
    mkfs.vfat -n LAMBOOT "$img" >/dev/null
    mmd -i "$img" ::/EFI ::/EFI/BOOT ::/EFI/LamBoot
    mcopy -i "$img" "$efi" ::/EFI/BOOT/BOOTX64.EFI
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
    timeout "$secs" qemu-system-x86_64 "${accel[@]}" \
        -machine q35 -m 1024 \
        -drive if=pflash,format=raw,readonly=on,file="$code" \
        -drive if=pflash,format=raw,file="${work}/${name}.vars" \
        -drive format=raw,file="${work}/${name}.img" \
        -net none -display none -vga none -monitor none -no-reboot \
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
# z-bad sorts first and is the default. Its initrd doesn't exist, so the
# kernel's EFI stub gives up and calls Exit.
img=$(new_esp trap)
entry "$img" z-bad.conf "Bad entry" 'console=ttyS0 lbbad initrd=\nope.img'
entry "$img" a-good.conf "Good entry" 'console=ttyS0 lbgood panic=0'
policy "$img" 'version = 1\n'
boot trap
if has trap 'Found 2 boot entries'; then ok "shared-kernel: both entries on one kernel are listed"
else fail "shared-kernel: expected two boot entries" trap; fi
if has trap "'Bad entry' failed to start" && has trap 'Command line: console=ttyS0 lbgood'; then
    ok "exit-trap: the failing entry came back and the other one started"
else fail "exit-trap: expected the bad entry to fail and the good one to start" trap; fi

# --- sb-required --------------------------------------------------------------
img=$(new_esp sbreq)
entry "$img" a.conf "Entry" 'console=ttyS0 panic=0'
policy "$img" 'version = 1\ndefault_timeout_ms = 1000\n[security]\nsecure_boot_required = true\n'
boot sbreq 25
if has sbreq 'secure_boot_required' && ! has sbreq 'Linux version'; then
    ok "sb-required: the menu is held and no kernel starts"
else fail "sb-required: expected a held menu and no kernel" sbreq; fi

# --- no-loader-dir ------------------------------------------------------------
img=$(new_esp noloader)
boot noloader 20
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

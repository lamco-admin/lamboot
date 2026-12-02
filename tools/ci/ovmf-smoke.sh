#!/usr/bin/env bash
# Boot a built LamBoot in OVMF, headless, and check it starts.
#
# usage: tools/ci/ovmf-smoke.sh PATH/TO/lambootx64.efi [SECONDS]
#
# Catches what compiling can't: a binary that doesn't link or load, or that
# dies before it prints its banner (the Rust 1.99.0 UEFI link failure was one).
# Secure Boot is off and the ESP holds no kernel, so LamBoot should start,
# find nothing to boot and wait at its menu. Needs qemu-system-x86_64, OVMF
# (Debian/Ubuntu package `ovmf`) and mtools.
set -euo pipefail

efi="${1:?usage: $0 PATH/TO/lambootx64.efi [SECONDS]}"
secs="${2:-25}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
version=$(grep -m1 -E '^version = "' "${repo}/Cargo.toml" | cut -d'"' -f2)

code=/usr/share/OVMF/OVMF_CODE_4M.fd
vars_template=/usr/share/OVMF/OVMF_VARS_4M.fd
[ -r "$code" ] && [ -r "$vars_template" ] || { echo "OVMF not found under /usr/share/OVMF" >&2; exit 2; }
[ -r "$efi" ] || { echo "no such binary: $efi" >&2; exit 2; }

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$vars_template" "${work}/vars.fd"

esp="${work}/esp.img"
dd if=/dev/zero of="$esp" bs=1M count=64 status=none
mkfs.vfat -n LAMBOOT "$esp" >/dev/null
mmd -i "$esp" ::/EFI ::/EFI/BOOT ::/EFI/LamBoot
mcopy -i "$esp" "$efi" ::/EFI/BOOT/BOOTX64.EFI
mcopy -i "$esp" "$efi" ::/EFI/LamBoot/lambootx64.efi

serial="${work}/serial.log"
timeout "$secs" qemu-system-x86_64 \
    -machine q35 -m 512 \
    -drive if=pflash,format=raw,readonly=on,file="$code" \
    -drive if=pflash,format=raw,file="${work}/vars.fd" \
    -drive format=raw,file="$esp" \
    -net none -display none -vga none -monitor none \
    -serial file:"$serial" </dev/null >/dev/null 2>"${work}/qemu.err" || true

banner="LamBoot v${version}"
if grep -qF "$banner" "$serial"; then
    echo "ok: ${banner} started in OVMF"
    grep -F "$banner" "$serial" | head -1
    exit 0
fi
echo "FAIL: '${banner}' not on the serial console within ${secs}s" >&2
echo "--- serial (last 40 lines) ---" >&2
tail -n 40 "$serial" >&2 || true
echo "--- qemu stderr ---" >&2
head -n 20 "${work}/qemu.err" >&2 || true
exit 1

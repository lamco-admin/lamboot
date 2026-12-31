#!/usr/bin/env bash
# Boot LamBoot in QEMU, record every write it makes to the ESP, then check the
# disk as a power cut after each of those writes would leave it (replay.py).
#
# usage: run.sh LAMBOOT.efi [WORKDIR]
# Needs qemu with KVM, OVMF, mtools, mkfs.vfat and a readable kernel in /boot
# (or KERNEL=path). The kernel finds no root and panics; LamBoot's writes are
# all made by then.
set -euo pipefail

efi=${1:?usage: run.sh LAMBOOT.efi [WORKDIR]}
work=${2:-$(mktemp -d /var/tmp/lamboot-power-cut.XXXXXX)}
here=$(cd "$(dirname "$0")" && pwd)
kernel=${KERNEL:-$(ls -1 /boot/vmlinuz-* | head -1)}
mkfs=$(command -v mkfs.vfat || echo /usr/sbin/mkfs.vfat)
mkdir -p "$work"
img="$work/esp.img"

rm -f "$img"
truncate -s 128M "$img"
"$mkfs" -F 32 "$img" >/dev/null
for d in EFI EFI/BOOT EFI/LamBoot EFI/LamBoot/reports loader loader/entries; do
    mmd -i "$img" "::/$d"
done
mcopy -i "$img" "$efi" ::/EFI/BOOT/BOOTX64.EFI
mcopy -i "$img" "$kernel" ::/vmlinuz
printf 'title  power cut test\nlinux  /vmlinuz\noptions console=ttyS0 panic=-1\n' > "$work/entry.conf"
mcopy -i "$img" "$work/entry.conf" ::/loader/entries/test+9.conf
cp /usr/share/OVMF/OVMF_VARS_4M.fd "$work/vars.fd"

boot() {
    timeout 180 qemu-system-x86_64 -machine q35 -enable-kvm -cpu host -m 1024 \
        -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
        -drive if=pflash,format=raw,file="$work/vars.fd" \
        -blockdev "$1" -device virtio-blk-pci,drive=esp,bootindex=0 \
        -nic none -display none -no-reboot -serial file:"$work/serial.log"
}

# The first boot leaves the reports and logs a later one has to keep.
boot "driver=file,node-name=esp,filename=$img"
cp "$img" "$work/before.img"
: > "$work/writes.log"
boot "driver=blklogwrites,node-name=esp,file.driver=file,file.filename=$img,log.driver=file,log.filename=$work/writes.log"

python3 -I "$here/replay.py" "$work/before.img" "$work/writes.log"

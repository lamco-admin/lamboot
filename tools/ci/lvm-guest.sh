#!/usr/bin/env bash
# Run LVM2 commands against a disk image inside a short-lived QEMU guest, where
# the image is a real block device. The LVM2 tools work only on block devices,
# and a container runner has no loop device to give them; the guest needs no
# root and no device of the host's.
#
# usage: tools/ci/lvm-guest.sh --initramfs MODULES_DIR OUT
#        tools/ci/lvm-guest.sh KERNEL INITRAMFS DISK COMMANDS
#
# The first form packs the host's busybox and lvm, their libraries and the
# virtio and device-mapper modules under MODULES_DIR (.../lib/modules/VERSION,
# of the kernel that will run it). The second boots it with DISK as /dev/vda and
# runs the shell file COMMANDS. Lines the commands print as "LBLVM name=value"
# come out as "name=value"; the status is 0 only if every command succeeded.
set -euo pipefail

usage="usage: $0 --initramfs MODULES_DIR OUT | $0 KERNEL INITRAMFS DISK COMMANDS"
work=$(mktemp -d "${TMPDIR:-/var/tmp}/lvm-guest.XXXXXX")
trap 'rm -rf "$work"' EXIT
root="${work}/root"

# pack NAME PATH: the program at PATH, as /bin/NAME, with the libraries it loads.
pack() {
    local lib
    cp -L "$2" "${root}/bin/$1"
    # ldd fails on a static binary, which needs nothing more.
    for lib in $(ldd "$2" 2>/dev/null | grep -o '/[^ ]*' || true); do
        mkdir -p "${root}$(dirname "$lib")"
        cp -L "$lib" "${root}${lib}"
    done
}

build_initramfs() {
    local modules="$1" out="$2" version base module verb path name
    [ -d "$modules" ] || { echo "no modules directory: $modules" >&2; exit 2; }
    version=$(basename "$modules")
    base="${work}/modbase"
    # modprobe wants BASE/lib/modules/VERSION; an unpacked package has no modules.dep.
    mkdir -p "${base}/lib/modules/${version}"
    cp -a "${modules}/." "${base}/lib/modules/${version}/"
    depmod -b "$base" "$version"
    mkdir -p "${root}/bin" "${root}/dev" "${root}/proc" "${root}/sys" "${root}/etc/lvm" "${root}/run/lock/lvm" "${root}/modules"
    pack busybox "$(command -v busybox)"
    pack lvm "$(PATH="$PATH:/usr/sbin:/sbin" command -v lvm)"
    : > "${root}/modules.order"
    for module in virtio_pci virtio_blk dm_mod; do
        while read -r verb path _; do
            [ "$verb" = insmod ] || continue
            name=$(basename "$path")
            case "$name" in
                *.xz) name="${name%.xz}"; xz -dc "$path" > "${root}/modules/${name}" ;;
                *.zst) name="${name%.zst}"; zstd -dcq "$path" > "${root}/modules/${name}" ;;
                *.gz) name="${name%.gz}"; gzip -dc "$path" > "${root}/modules/${name}" ;;
                *) cp "$path" "${root}/modules/${name}" ;;
            esac
            grep -qx "$name" "${root}/modules.order" || echo "$name" >> "${root}/modules.order"
        done < <(PATH="$PATH:/usr/sbin:/sbin" modprobe -d "$base" -S "$version" --show-depends "$module")
    done
    cat > "${root}/etc/lvm/lvm.conf" <<'CONF'
devices { filter = [ "a|^/dev/vda$|", "r|.*|" ] use_devicesfile = 0 obtain_device_list_from_udev = 0 external_device_info_source = "none" }
activation { udev_sync = 0 udev_rules = 0 verify_udev_operations = 0 monitoring = 0 }
global { use_lvmpolld = 0 notify_dbus = 0 system_id_source = "none" }
backup { backup = 0 archive = 0 }
CONF
    cat > "${root}/init" <<'INIT'
#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin LVM_SYSTEM_DIR=/etc/lvm
mount -t devtmpfs devtmpfs /dev
mount -t proc proc /proc
mount -t sysfs sysfs /sys
while read -r module; do insmod "/modules/$module"; done < /modules.order
tries=0
while [ ! -b /dev/vda ] && [ "$tries" -lt 300 ]; do sleep 0.1; tries=$((tries + 1)); done
if sh -e /commands; then echo LBLVM-OK; else echo LBLVM-FAILED; fi
sync
poweroff -f
INIT
    chmod 755 "${root}/init"
    (cd "$root" && find . | cpio -o -H newc --quiet | gzip -1) > "$out"
}

run_guest() {
    local kernel="$1" initramfs="$2" disk="$3" commands="$4" qemu console
    local machine=() accel=()
    case "$(uname -m)" in
        aarch64) qemu=qemu-system-aarch64 console=ttyAMA0 machine=(-machine virt -cpu cortex-a57) ;;
        *) qemu=qemu-system-x86_64 console=ttyS0 machine=(-machine q35) ;;
    esac
    [ ! -w /dev/kvm ] || accel=(-enable-kvm -cpu host)
    # The kernel unpacks concatenated archives in order, so the commands ride in a second one.
    mkdir "${work}/extra"
    cp "$commands" "${work}/extra/commands"
    cp "$initramfs" "${work}/initramfs"
    (cd "${work}/extra" && echo commands | cpio -o -H newc --quiet | gzip -1) >> "${work}/initramfs"
    timeout 300 "$qemu" "${machine[@]}" "${accel[@]}" -m 512 -display none -no-reboot -monitor none \
        -nic none -serial "file:${work}/serial" -drive "file=${disk},format=raw,if=virtio" \
        -kernel "$kernel" -initrd "${work}/initramfs" -append "console=${console} quiet panic=-1" </dev/null >&2 || true
    tr -d '\r' < "${work}/serial" > "${work}/log"
    sed -n 's/^LBLVM //p' "${work}/log"
    grep -q '^LBLVM-OK$' "${work}/log" || { tail -n 25 "${work}/log" >&2; return 1; }
}

if [ "${1:-}" = --initramfs ]; then
    [ "$#" -eq 3 ] || { echo "$usage" >&2; exit 2; }
    build_initramfs "$2" "$3"
else
    [ "$#" -eq 4 ] || { echo "$usage" >&2; exit 2; }
    run_guest "$@"
fi

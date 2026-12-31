#!/bin/bash
# Builds three LVM physical volumes, each with a logical volume holding a real
# filesystem (ext4, btrfs, FAT), and writes the expected tree of each as a
# manifest in the format the reader tests read.
#
# Uses the LVM2 tools on a loop device, the way lamlvm's own fixtures are made, so
# it needs sudo. Each run creates a volume group with a unique name, and removes
# its loop device and deactivates the group when it ends. LVM's devices file must
# be off (use_devicesfile=0, the Debian default), or pvcreate on a loop device
# would add it there.
#
# The expected contents come from the source tree the script writes. As a second
# check the script mounts each filesystem through the kernel and requires the
# kernel's listing to equal that tree.
#
# Requires: sudo, lvm2, e2fsprogs, btrfs-progs, dosfstools, python3, zstd.
# Usage: ./vendor-lvm.sh
set -euo pipefail
export PATH="/usr/sbin:/sbin:$PATH"

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d /var/tmp/lamboot-lvm-fixtures.XXXXXX)"
MNT="$WORK/mnt"
mkdir -p "$MNT"
LOOP=""
VG=""
cleanup() {
    sudo umount "$MNT" 2>/dev/null || true
    [ -z "$VG" ] || sudo vgchange -an "$VG" >/dev/null 2>&1 || true
    [ -z "$LOOP" ] || sudo losetup -d "$LOOP" 2>/dev/null || true
    rm -rf "$WORK"
}
trap cleanup EXIT

python3 - "$HERE" "$WORK" <<'PY'
import hashlib, os, subprocess, sys

here, work = sys.argv[1:]
MNT = os.path.join(work, "mnt")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def pattern(tag, size):
    out = bytearray()
    block = 0
    while len(out) < size:
        out += hashlib.sha256(f"{tag}-{block}".encode()).digest()
        block += 1
    return bytes(out[:size])


def run(*cmd, **kw):
    return subprocess.run(cmd, check=True, **kw)


# The source tree. FAT has no symlinks, so it leaves the link out.
files = {
    "/vmlinuz-6.1.0-test": pattern("kernel", 3000),
    "/initrd.img-6.1.0-test": pattern("initrd", 70000),
    "/os-release": b'NAME="Test Linux"\nVERSION="1"\n',
    "/loader/entries/test.conf": b"title Test\nlinux /vmlinuz-6.1.0-test\ninitrd /initrd.img-6.1.0-test\n",
    "/grub/grub.cfg": b"set timeout=5\nmenuentry 'Test' { linux /vmlinuz-6.1.0-test }\n",
}
dirs = ["/loader", "/loader/entries", "/grub", "/empty.d"]
link = ("/vmlinuz", "vmlinuz-6.1.0-test")


def kernel_listing():
    seen = set()
    for here_dir, subdirs, names in os.walk(MNT):
        for entry in subdirs + names:
            full = os.path.join(here_dir, entry)
            seen.add("/" + os.path.relpath(full, MNT))
    return seen


for kind in ("ext4", "btrfs", "fat"):
    image = os.path.join(work, f"lvm-{kind}.img")
    with open(image, "wb") as f:
        f.truncate(32 * 1024 * 1024)
    loop = run("sudo", "losetup", "-f", "--show", image, capture_output=True, text=True).stdout.strip()
    vg = f"lbfix{kind}{os.getpid()}"
    # The shell trap reads these two names.
    open(os.path.join(work, "state"), "w").write(f"{loop} {vg}\n")
    run("sudo", "pvcreate", "-q", "-ff", "-y", loop)
    run("sudo", "vgcreate", "-q", "-s", "1m", vg, loop)
    run("sudo", "lvcreate", "-q", "-y", "-L", "16M", "-n", "boot", vg)
    dev = f"/dev/{vg}/boot"
    if kind == "ext4":
        run("sudo", "mkfs.ext4", "-q", "-F", dev)
    elif kind == "btrfs":
        run("sudo", "mkfs.btrfs", "-q", "-f", "-M", dev)
    else:
        run("sudo", "mkfs.vfat", dev, capture_output=True)
    opts = f"uid={os.getuid()},gid={os.getgid()}" if kind == "fat" else "rw"
    run("sudo", "mount", "-o", opts, dev, MNT)
    run("sudo", "chown", f"{os.getuid()}:{os.getgid()}", MNT)
    for d in dirs:
        os.makedirs(MNT + d, exist_ok=True)
    for path, data in files.items():
        open(MNT + path, "wb").write(data)
    if kind != "fat":
        os.symlink(link[1], MNT + link[0])
    run("sync")

    want = set(dirs) | set(files)
    if kind != "fat":
        want.add(link[0])
    if kind == "ext4":
        want.add("/lost+found")
    got = kernel_listing()
    assert got == want, f"{kind}: kernel shows {sorted(got ^ want)}"
    run("sudo", "umount", MNT)
    run("sudo", "vgchange", "-an", "-q", vg)
    run("sudo", "losetup", "-d", loop)
    open(os.path.join(work, "state"), "w").write("")

    raw_out = os.path.join(here, f"lvm-{kind}.img.zst")
    run("zstd", "-q", "-19", "-f", image, "-o", raw_out)
    rows = [("d", d, "-", "-") for d in dirs]
    rows += [("f", p, str(len(b)), sha(b)) for p, b in files.items()]
    if kind != "fat":
        rows.append(("l", link[0], "-", link[1]))
    if kind == "ext4":
        rows.append(("d", "/lost+found", "-", "-"))
    with open(os.path.join(here, f"lvm-{kind}.tsv"), "w", encoding="utf-8") as out:
        out.write("# type\tpath\tsize\tsha256 (files) or target (symlinks)\n")
        for row in sorted(rows, key=lambda r: r[1]):
            out.write("\t".join(row) + "\n")
    print(f"{kind}: volume group {vg}, listing checked, {os.path.getsize(raw_out)} bytes")
PY

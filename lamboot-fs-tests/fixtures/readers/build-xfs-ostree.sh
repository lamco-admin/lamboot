#!/usr/bin/env bash
# Builds the XFS image for an ostree-style boot partition, written by the Linux
# kernel on a loop mount.
#
# ostree keeps its BLS entries in a generation directory and points `loader` at
# it, so a path like /loader/entries/x.conf goes through a symlinked directory.
# The image also carries what the symlink-following tests need: absolute and
# `..` targets, a link to a link, `..` after a link, chains of 40 and 41 hops, a
# loop, a dangling link, a link that climbs above the root, and one directory
# entry whose name isn't UTF-8 (XFS allows any bytes but NUL and `/`).
#
# The manifest lists what a UTF-8-only reader should show, so the entry with the
# bad name is left out of it. A copy of the image with the NEEDSREPAIR bit set
# in its primary superblock (xfs_db recomputes the CRC) is the second output:
# the kernel writes that bit only when xfs_repair is interrupted. Requires: xfsprogs, python3, zstd, sudo (loop
# mount). Usage: ./build-xfs-ostree.sh
set -euo pipefail
export PATH="$PATH:/sbin:/usr/sbin"

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d /var/tmp/lamboot-xfs-ostree.XXXXXX)"
M=""
cleanup() {
  if [ -n "$M" ]; then sudo umount "$M" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup EXIT

truncate -s 320M "$WORK/img"
mkfs.xfs -q -f -L lbostree "$WORK/img"
M="$WORK/mnt"
mkdir "$M"
sudo mount -o loop "$WORK/img" "$M"
sudo chown "$(id -u):$(id -g)" "$M"

os=fedora-3f2a9c
mkdir -p "$M/loader.1/entries" "$M/ostree/$os-0" "$M/ostree/$os-1"
for gen in 0 1; do
  printf 'LAMBOOT-KERNEL-%s\n' "$gen" > "$M/ostree/$os-$gen/vmlinuz-6.1.0-test"
  printf 'LAMBOOT-INITRD-%s\n' "$gen" > "$M/ostree/$os-$gen/initramfs-6.1.0-test.img"
  printf 'title Fedora (6.1.0-test) %s\nversion 6.1.0-test\nlinux /ostree/%s-%s/vmlinuz-6.1.0-test\ninitrd /ostree/%s-%s/initramfs-6.1.0-test.img\noptions root=/dev/vda3 ostree=/ostree/boot.1/%s/%s/%s\n' \
    "$gen" "$os" "$gen" "$os" "$gen" "$os" "abc" "$gen" > "$M/loader.1/entries/ostree-$((2 - gen))-fedora.conf"
done
# Not UTF-8: 0xFF can't start or continue a UTF-8 sequence.
printf 'title not reachable\n' > "$M/loader.1/entries/$(printf 'bad-\377-name.conf')"

ln -s loader.1 "$M/loader"
ln -s /loader.1 "$M/absolute"
ln -s ../loader.1 "$M/ostree/up-and-over"
ln -s loader "$M/link-to-link"
ln -s "ostree/$os-1" "$M/current"
ln -s current/vmlinuz-6.1.0-test "$M/kernel-through-link"
ln -s "$os-1" "$M/ostree/default"
# `..` after a link goes to the parent of the directory the link led into
# (/ostree), not to the parent of the link (/).
ln -s current/.. "$M/parent-of-current"
ln -s loop-b "$M/loop-a"
ln -s loop-a "$M/loop-b"
ln -s nowhere "$M/dangling"
ln -s ../../../etc "$M/escape"
ln -s ostree/default/vmlinuz-6.1.0-test "$M/a-file-link"
for i in $(seq 0 38); do ln -s "hop40-$((i + 1))" "$M/hop40-$i"; done
ln -s loader.1 "$M/hop40-39"
for i in $(seq 0 39); do ln -s "hop41-$((i + 1))" "$M/hop41-$i"; done
ln -s loader.1 "$M/hop41-40"

sync
python3 - "$M" "$WORK/manifest.tsv" <<'PY'
import hashlib, os, sys

root, manifest = os.fsencode(sys.argv[1]), sys.argv[2]
rows = []
for dirpath, dirs, files in os.walk(root):
    for name in sorted(dirs + files):
        full = os.path.join(dirpath, name)
        try:
            os.fsdecode(name).encode("utf-8")
        except UnicodeEncodeError:
            continue
        rel = os.path.join(dirpath, name)[len(root):].decode("utf-8")
        if os.path.islink(full):
            rows.append(("l", rel, "-", os.fsdecode(os.readlink(full))))
        elif os.path.isdir(full):
            rows.append(("d", rel, "-", "-"))
        else:
            data = open(full, "rb").read()
            rows.append(("f", rel, str(len(data)), hashlib.sha256(data).hexdigest()))
    dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(dirpath, d))]
with open(manifest, "w") as out:
    out.write("# type\tpath\tsize\tsha256 (files) or target (symlinks)\n")
    for row in sorted(set(rows), key=lambda r: r[1]):
        out.write("\t".join(row) + "\n")
PY
sudo umount "$M"
M=""
zstd -q -19 -f "$WORK/img" -o "$HERE/xfs-v5_ostree.img.zst"
cp "$WORK/manifest.tsv" "$HERE/xfs-v5_ostree.tsv"

incompat=$(xfs_db -r -c 'sb 0' -c 'p features_incompat' "$WORK/img" | awk '{print $3}')
xfs_db -x -c 'sb 0' -c "write features_incompat $(printf '0x%x' $((incompat | 0x10)))" "$WORK/img" >/dev/null
zstd -q -19 -f "$WORK/img" -o "$HERE/xfs-v5_needsrepair.img.zst"
ls -l "$HERE"/xfs-v5_ostree.* "$HERE/xfs-v5_needsrepair.img.zst"

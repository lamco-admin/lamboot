#!/usr/bin/env bash
# Builds the two btrfs images for a kernel-sized file on a small filesystem.
#
# `mkfs.btrfs -r` makes the image as large as the tree needs, not as large as the
# file it was given. A 32 MiB file on a 128 MiB request comes out 141 MiB, with
# the file's last extents in data chunks that start past 128 MiB. That is how the
# CI `btrfs-boot` scenario once ended in VOLUME_CORRUPTED: its partition kept the
# 128 MiB it was sized for, and the tail of the kernel sat past the partition end.
#
#   btrfs-large_multichunk  the image as mkfs.btrfs made it, whole: a 32 MiB file
#                           spread over five 8 MiB data chunks, which must read
#   btrfs-large_cut         the same image cut to 128 MiB, as that partition was:
#                           the tail extents lie outside the source
#
# The expectation is taken from the source tree (the manifest hashes it), not from
# any reader. Requires: python3, zstd, mkfs.btrfs (btrfs-progs; it lives in
# /sbin, which a user's PATH often lacks). Usage: ./build-btrfs-large.sh
set -euo pipefail
export PATH="$PATH:/sbin:/usr/sbin"

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d /var/tmp/lamboot-btrfs-large.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
SRC="$WORK/src"
SOURCE_DATE_EPOCH=1700000000

python3 - "$SRC" "$WORK/manifest.tsv" <<'PY'
import hashlib, os, sys

root, manifest = sys.argv[1], sys.argv[2]
kernel = bytes((i * 7 + 3) % 251 for i in range(32 * 1024 * 1024))
conf = b"title Large\nversion 1\nlinux /vmlinuz\n"

os.makedirs(os.path.join(root, "loader/entries"))
open(os.path.join(root, "vmlinuz"), "wb").write(kernel)
open(os.path.join(root, "loader/entries/a.conf"), "wb").write(conf)
os.symlink("vmlinuz", os.path.join(root, "vmlinuz-link"))

rows = [
    ("d", "/loader", 0, "-"),
    ("d", "/loader/entries", 0, "-"),
    ("f", "/loader/entries/a.conf", len(conf), hashlib.sha256(conf).hexdigest()),
    ("f", "/vmlinuz", len(kernel), hashlib.sha256(kernel).hexdigest()),
    ("l", "/vmlinuz-link", 0, "vmlinuz"),
]
with open(manifest, "w", encoding="utf-8") as out:
    out.write("# type\tpath\tsize\tsha256 (files) or target (symlinks)\n")
    for kind, path, size, extra in sorted(rows, key=lambda r: r[1]):
        out.write(f"{kind}\t{path}\t{size}\t{extra}\n")
PY

find "$SRC" -exec touch -h -d @"$SOURCE_DATE_EPOCH" {} +
truncate -s 128M "$WORK/whole.img"
mkfs.btrfs -q -f -L lbvol -U 5d0e9a52-6f0a-4c6e-9d57-1f0f2a6b7c01 -r "$SRC" "$WORK/whole.img" > /dev/null
[ "$(stat -c %s "$WORK/whole.img")" -gt $((128 * 1024 * 1024)) ] \
    || { echo "mkfs.btrfs did not grow the image past 128 MiB; the cut would drop nothing" >&2; exit 1; }

cp --sparse=always "$WORK/whole.img" "$WORK/cut.img"
truncate -s 128M "$WORK/cut.img"

for pair in whole:multichunk cut:cut; do
    zstd -q -19 --long=27 -f -o "$HERE/btrfs-large_${pair#*:}.img.zst" "$WORK/${pair%%:*}.img"
    cp "$WORK/manifest.tsv" "$HERE/btrfs-large_${pair#*:}.tsv"
    printf '%-24s %8d bytes\n' "btrfs-large_${pair#*:}" "$(stat -c %s "$HERE/btrfs-large_${pair#*:}.img.zst")"
done

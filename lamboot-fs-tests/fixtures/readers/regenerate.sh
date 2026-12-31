#!/usr/bin/env bash
# Rebuilds the reader fixtures from one source tree.
#
# The expected contents (tree-full.tsv) are taken from the source tree itself, not
# from any image or any reader, so a reader that misreads a file can't also
# produce the expectation it is checked against. Each image is then built from
# that tree with the format's own tool.
#
# Requires: python3, zstd, mkfs.erofs, mksquashfs, xorriso. Usage: ./regenerate.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d /var/tmp/lamboot-readers.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT
SRC="$WORK/src"

python3 - "$SRC" "$HERE/tree-full.tsv" <<'PY'
import hashlib, os, sys

root, manifest = sys.argv[1], sys.argv[2]


def pattern(n, seed):
    # A counting pattern that differs per file, so a read from the wrong file or
    # the wrong offset can't match by accident.
    return bytes((i * 7 + seed) % 251 for i in range(n))


def noise(n):
    # Deterministic and incompressible, so compressed formats store it raw.
    out, x = bytearray(), 0x9E3779B97F4A7C15
    while len(out) < n:
        x ^= (x << 13) & 0xFFFFFFFFFFFFFFFF
        x ^= x >> 7
        x ^= (x << 17) & 0xFFFFFFFFFFFFFFFF
        out += x.to_bytes(8, "little")
    return bytes(out[:n])


files = {
    "readme.txt": b"reader fixture\n",
    "empty": b"",
    "small.bin": pattern(100, 1),
    "multi.bin": pattern(300_000, 2),
    "zeros.bin": bytes(1 << 20),
    "noise.bin": noise(100_000),
    "boot/vmlinuz-6.12.0-fixture": pattern(65_536, 3),
    "boot/initramfs-6.12.0-fixture.img": pattern(131_072, 4),
    "boot/loader/entries/fixture.conf": b"title Fixture\nlinux /boot/vmlinuz\ninitrd /boot/initramfs-6.12.0-fixture.img\n",
    "deep/a/b/c/d/leaf.txt": b"leaf\n",
    "\u00fcn\u00ef.txt": "unicode name\n".encode(),
    ("n" * 200) + ".txt": b"a 200 character name\n",
}
links = {
    "link-to-readme": "readme.txt",
    "boot/vmlinuz": "vmlinuz-6.12.0-fixture",
}

dirs = set()
for rel, data in files.items():
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)
for rel, target in links.items():
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    os.symlink(target, path)
for rel in list(files) + list(links):
    parts = rel.split("/")[:-1]
    for i in range(1, len(parts) + 1):
        dirs.add("/".join(parts[:i]))

rows = []
for rel in sorted(dirs):
    rows.append(("d", "/" + rel, 0, "-"))
for rel, data in files.items():
    rows.append(("f", "/" + rel, len(data), hashlib.sha256(data).hexdigest()))
for rel, target in links.items():
    rows.append(("l", "/" + rel, 0, target))
with open(manifest, "w", encoding="utf-8") as out:
    out.write("# type\tpath\tsize\tsha256 (files) or target (symlinks)\n")
    for kind, path, size, extra in sorted(rows, key=lambda r: r[1]):
        out.write(f"{kind}\t{path}\t{size}\t{extra}\n")
PY

# Fixed timestamps, so a rebuild changes bytes only when the content changes.
export SOURCE_DATE_EPOCH=1700000000
find "$SRC" -exec touch -h -d @"$SOURCE_DATE_EPOCH" {} +

build() { # name tool-command...
    local name="$1"; shift
    "$@" > /dev/null
    zstd -q -19 --rm -f -o "$HERE/$name.img.zst" "$WORK/$name.img"
    printf '%-14s %8d bytes\n' "$name" "$(stat -c %s "$HERE/$name.img.zst")"
}

build erofs-lz4hc mkfs.erofs -zlz4hc -T"$SOURCE_DATE_EPOCH" "$WORK/erofs-lz4hc.img" "$SRC"
build squash-gzip mksquashfs "$SRC" "$WORK/squash-gzip.img" -comp gzip -noappend -all-root -no-xattrs -quiet
build squash-zstd mksquashfs "$SRC" "$WORK/squash-zstd.img" -comp zstd -noappend -all-root -no-xattrs -quiet
build iso9660-rr xorriso -as mkisofs -quiet -R -J -V READERS -o "$WORK/iso9660-rr.img" "$SRC"

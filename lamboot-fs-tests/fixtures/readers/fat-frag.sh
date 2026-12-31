#!/usr/bin/env bash
# Build fat-frag.img.zst and fat-frag.tsv: a FAT32 volume with 512-byte clusters
# (the layout that made the native reader slow) holding files whose clusters
# aren't in order. The expectation is the tree this script writes, hashed before
# it goes into the image. mkfs.vfat and mcopy build it without root.
#
#   FRAG.BIN   a fragmented cluster chain (see the python below).
#   BIG.BIN    2 MiB laid out in one run.
set -euo pipefail

PATH="$PATH:/sbin:/usr/sbin"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/var/tmp}/fat-frag.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

IMG="$WORK/fat-frag.img"
truncate -s 40M "$IMG"
mkfs.vfat -F 32 -s 1 -n FATFRAG "$IMG" >/dev/null

python3 -I - "$WORK" "$IMG" "$HERE/fat-frag.tsv" <<'PY'
import hashlib, os, struct, subprocess, sys

work, img, manifest = sys.argv[1:4]
src = os.path.join(work, "src")
os.makedirs(src)

def content(seed, size):
    out = bytearray()
    block = 0
    while len(out) < size:
        out += struct.pack("<QQ", seed, block) * 32
        block += 1
    return bytes(out[:size])

files = {
    "A.BIN": (1, 64 * 1024),
    "B.BIN": (2, 192 * 1024),
    "C.BIN": (3, 64 * 1024),
}
later = {
    "FRAG.BIN": (4, 640 * 1024 + 123),
    "BIG.BIN": (5, 2 * 1024 * 1024),
    "ODD.BIN": (6, 1000),
    "EMPTY.BIN": (7, 0),
}
tree = []

def put(name, seed, size, dest="::/"):
    data = content(seed, size)
    path = os.path.join(src, name)
    with open(path, "wb") as f:
        f.write(data)
    subprocess.run(["mcopy", "-i", img, path, dest + name], check=True)
    tree.append(("f", "/" + name, size, hashlib.sha256(data).hexdigest()))

for name, (seed, size) in files.items():
    put(name, seed, size)
subprocess.run(["mdel", "-i", img, "::/B.BIN"], check=True)
tree = [t for t in tree if t[1] != "/B.BIN"]
for name, (seed, size) in later.items():
    put(name, seed, size)
subprocess.run(["mmd", "-i", img, "::/BOOT"], check=True)
tree.append(("d", "/BOOT", 0, "-"))
put("KERNEL.IMG", 8, 300 * 1024 + 1, "::/BOOT/")
tree[-1] = ("f", "/BOOT/KERNEL.IMG") + tree[-1][2:]

with open(manifest, "w", encoding="utf-8") as out:
    out.write("# type\tpath\tsize\tsha256 (files) or target (symlinks)\n")
    for kind, path, size, detail in sorted(tree, key=lambda t: t[1]):
        out.write(f"{kind}\t{path}\t{size}\t{detail}\n")

# mtools allocates forward from its last allocation and never reuses B's gap, so
# fragment FRAG.BIN here: cut its clusters into runs of 16 and lay the runs out
# in reverse order, moving the data and relinking both FAT copies and the
# directory entry to match.
fat = bytearray(open(img, "rb").read())
bps, spc, rsvd, nfats = int.from_bytes(fat[11:13], "little"), fat[13], int.from_bytes(fat[14:16], "little"), fat[16]
fat_sectors = int.from_bytes(fat[36:40], "little")
root = int.from_bytes(fat[44:48], "little")
data_start = (rsvd + nfats * fat_sectors) * bps
cluster_bytes = bps * spc

def entry_at(n):
    return rsvd * bps + 4 * n

def next_of(n):
    return int.from_bytes(fat[entry_at(n):entry_at(n) + 4], "little") & 0x0FFFFFFF

def cluster_offset(n):
    return data_start + (n - 2) * cluster_bytes

root_at = cluster_offset(root)
slot = next(at for at in range(root_at, root_at + cluster_bytes * 4, 32) if fat[at:at + 11] == b"FRAG    BIN")
first = int.from_bytes(fat[slot + 26:slot + 28], "little") | int.from_bytes(fat[slot + 20:slot + 22], "little") << 16
old = [first]
while next_of(old[-1]) < 0x0FFFFFF8:
    old.append(next_of(old[-1]))

runs = [old[i:i + 16] for i in range(0, len(old), 16)]
new = [c for run in reversed(runs) for c in run]
assert new != old and sorted(new) == sorted(old)
data = [bytes(fat[cluster_offset(c):cluster_offset(c) + cluster_bytes]) for c in old]
for logical, c in enumerate(new):
    fat[cluster_offset(c):cluster_offset(c) + cluster_bytes] = data[logical]
for copy in range(nfats):
    base = (rsvd + copy * fat_sectors) * bps
    for logical, c in enumerate(new):
        link = 0x0FFFFFFF if logical == len(new) - 1 else new[logical + 1]
        fat[base + 4 * c:base + 4 * c + 4] = link.to_bytes(4, "little")
fat[slot + 26:slot + 28] = (new[0] & 0xFFFF).to_bytes(2, "little")
fat[slot + 20:slot + 22] = (new[0] >> 16).to_bytes(2, "little")
open(img, "wb").write(fat)
breaks = sum(1 for a, b in zip(new, new[1:]) if b != a + 1)
assert breaks >= 4, breaks
print("FRAG.BIN:", len(new), "clusters,", breaks, "breaks in the chain")
PY

zstd -q -19 -f "$IMG" -o "$HERE/fat-frag.img.zst"

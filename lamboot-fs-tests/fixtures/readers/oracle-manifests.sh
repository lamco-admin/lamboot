#!/usr/bin/env bash
# Vendors the cramfs, romfs and UDF images from the lamfold repository (no tool
# here can build them), writes their manifests, and vendors the images the EROFS
# reader must refuse.
#
# The expected contents don't come from lamfold. cramfs and UDF are extracted
# with 7z and hashed, and romfs, which 7z can't read, is described by the tree
# the crate's own test header says genromfs was given. A symlink isn't
# extracted as one by 7z, so the one cramfs symlink is stated from that same
# header.
#
# The UDF Bridge image is built here, with `sources` hidden from its ISO 9660
# tree so that the two trees can be told apart.
#
# Requires: python3, zstd, 7z, genisoimage (or GENISOIMAGE=path). Usage:
# ./oracle-manifests.sh [path/to/lamfold]
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LAMFOLD="${1:-$HOME/lamfold}"
FIX="$LAMFOLD/crates"
WORK="$(mktemp -d /var/tmp/lamboot-oracle.XXXXXX)"
trap 'rm -rf "$WORK"' EXIT

vendor() { # name source-image
    zstd -q -19 -f -o "$HERE/$1.img.zst" "$2"
    printf '%-8s %8d bytes\n' "$1" "$(stat -c %s "$HERE/$1.img.zst")"
}
vendor cramfs "$FIX/lamfold-cramfs/tests/fixtures/cramfs.img"
vendor romfs  "$FIX/lamfold-romfs/tests/fixtures/romfs.img"
vendor udf102 "$FIX/lamfold-udf/tests/fixtures/udf102.img"
vendor udf201 "$FIX/lamfold-udf/tests/fixtures/udf201.img"
# Only routed, not mounted: The published lamfold-udf reads 2048-byte blocks only.
vendor udf201-bs512 "$FIX/lamfold-udf/tests/fixtures/udf201-bs512.img"
BRIDGE="$WORK/bridge-src"
mkdir -p "$BRIDGE/sources"
printf 'udf bridge fixture\n' > "$BRIDGE/readme.txt"
printf 'a name ISO 9660 level 1 cannot hold\n' > "$BRIDGE/A Long Mixed-Case Name.txt"
python3 -c 'import sys; sys.stdout.buffer.write(bytes((i * 7 + 1) % 251 for i in range(300000)))' \
    > "$BRIDGE/sources/install.bin"
"${GENISOIMAGE:-genisoimage}" -quiet -udf -V BRIDGE -hide sources -o "$WORK/udf-bridge.img" "$BRIDGE"
vendor udf-bridge "$WORK/udf-bridge.img"

# Older lamfold-erofs releases refused these features, hence the names.
vendor refuse-erofs-fragments "$FIX/lamfold-erofs/tests/fixtures/refuse_fragments.erofs"
vendor refuse-erofs-48bit     "$FIX/lamfold-erofs/tests/fixtures/refuse_48bit.erofs"
vendor refuse-erofs-metabox   "$FIX/lamfold-erofs/tests/fixtures/refuse_metabox.erofs"

python3 - "$HERE" "$WORK" "$FIX" <<'PY'
import hashlib, os, subprocess, sys

here, work, fix = sys.argv[1:4]


def extract(image, name):
    out = os.path.join(work, name)
    subprocess.run(["7z", "x", "-y", f"-o{out}", image], check=True, stdout=subprocess.DEVNULL)
    return out


def rows_from_tree(root, skip=()):
    rows = []
    for dirpath, dirnames, filenames in os.walk(root):
        rel_dir = os.path.relpath(dirpath, root)
        if rel_dir != ".":
            rows.append(("d", "/" + rel_dir, 0, "-"))
        for name in filenames:
            rel = os.path.normpath(os.path.join(rel_dir, name))
            if rel in skip:
                continue
            data = open(os.path.join(dirpath, name), "rb").read()
            rows.append(("f", "/" + rel, len(data), hashlib.sha256(data).hexdigest()))
    return rows


def write(name, rows):
    with open(os.path.join(here, f"{name}.tsv"), "w", encoding="utf-8") as out:
        out.write("# type\tpath\tsize\tsha256 (files) or target (symlinks)\n")
        for kind, path, size, extra in sorted(rows, key=lambda r: r[1]):
            out.write(f"{kind}\t{path}\t{size}\t{extra}\n")


# cramfs: every file but the symlink, from 7z; the symlink from the test header.
cram = rows_from_tree(extract(f"{fix}/lamfold-cramfs/tests/fixtures/cramfs.img", "cramfs"), skip=("link.txt",))
cram.append(("l", "/link.txt", 0, "readme.txt"))
write("cramfs", cram)

for name in ("udf102", "udf201"):
    write(name, rows_from_tree(extract(f"{fix}/lamfold-udf/tests/fixtures/{name}.img", name)))
write("udf-bridge", rows_from_tree(extract(f"{work}/udf-bridge.img", "udf-bridge")))

# romfs: the tree genromfs was given, per the header of lamfold-romfs's test.
big = bytes(i % 256 for i in range(300_000))
romfs = [
    ("d", "/sub", 0, "-"),
    ("f", "/readme.txt", 16, hashlib.sha256(b"romfs root file\n").hexdigest()),
    ("f", "/sub/inner.txt", 12, hashlib.sha256(b"nested file\n").hexdigest()),
    ("f", "/big.dat", 300_000, hashlib.sha256(big).hexdigest()),
    ("l", "/link.txt", 0, "readme.txt"),
]
write("romfs", romfs)
PY

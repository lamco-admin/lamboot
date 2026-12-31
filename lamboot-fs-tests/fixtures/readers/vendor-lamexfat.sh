#!/usr/bin/env bash
# Vendors the two exFAT images from the lamexfat repository and writes the tree
# of each as a manifest in the format the reader tests read.
#
# The manifest is what the Linux exFAT driver shows, taken by mounting each image
# read-only on a loop device, so it needs sudo. Every file's SHA-256 is also
# checked against the sums lamexfat recorded when it wrote the images.
#
# Requires: sudo (for the loop mount), zstd, python3.
# Usage: ./vendor-lamexfat.sh [path/to/lamexfat]
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LAMEXFAT="${1:-$HOME/lamexfat}"
FIX="$LAMEXFAT/tests/fixtures"
WORK="$(mktemp -d /var/tmp/lamboot-exfat-fixtures.XXXXXX)"
MNT="$WORK/mnt"
mkdir -p "$MNT"
cleanup() { sudo umount "$MNT" 2>/dev/null || true; rm -rf "$WORK"; }
trap cleanup EXIT

# fix: a populated volume with a subdirectory. names: names outside ASCII, whose
# case-insensitive lookup needs the whole up-case table.
vendor() {
    local source="$1" name="$2" recorded="$3"
    cp "$FIX/$source" "$HERE/exfat-$name.img.zst"
    zstd -dqf "$FIX/$source" -o "$WORK/$name.img"
    sudo mount -o ro,loop "$WORK/$name.img" "$MNT"
    python3 - "$MNT" "$HERE/exfat-$name.tsv" "$FIX/$recorded" <<'PY'
import hashlib, os, sys

root, out_path, recorded_path = sys.argv[1:]
rows = []
for here, dirs, files in os.walk(root):
    for entry in dirs:
        rows.append(("d", "/" + os.path.relpath(os.path.join(here, entry), root), "-", "-"))
    for entry in files:
        full = os.path.join(here, entry)
        data = open(full, "rb").read()
        rows.append(("f", "/" + os.path.relpath(full, root), str(len(data)), hashlib.sha256(data).hexdigest()))

recorded = dict(line.strip().split("|") for line in open(recorded_path, encoding="utf-8") if "|" in line)
by_path = {path: digest for kind, path, _, digest in rows if kind == "f"}
for path, digest in recorded.items():
    assert by_path.get("/" + path) == digest, f"{path}: the mounted file differs from lamexfat's record"

with open(out_path, "w", encoding="utf-8") as out:
    out.write("# type\tpath\tsize\tsha256 (files) or target (symlinks)\n")
    for kind, path, size, extra in sorted(rows, key=lambda r: r[1]):
        out.write(f"{kind}\t{path}\t{size}\t{extra}\n")
PY
    sudo umount "$MNT"
}

vendor fix.exfat.zst fix MANIFEST
vendor names.exfat.zst names NAMES-MANIFEST

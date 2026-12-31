#!/usr/bin/env bash
# Vendors XFS images from the lamxfs repository and writes the expected tree of
# each as a manifest in the format the reader tests read.
#
# The clean images all carry one source tree, which lamxfs's regenerate.sh stages
# with printf, head, truncate and dd. This script rebuilds that tree's contents
# from the same recipe and takes its SHA-256 sums from that, then checks them
# against lamxfs's MANIFEST, so the two agree before anything is written. The
# dirty-log images instead take Linux's own listing: lamxfs mounted a copy of
# each (replaying its log) and saved every entry as a .tree file.
#
# Requires: python3. Usage: ./vendor-lamxfs.sh [path/to/lamxfs]
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LAMXFS="${1:-$HOME/lamxfs}"
FIX="$LAMXFS/tests/fixtures"

CLEAN=(v5_modern v5_nonrext64 v4_legacy v5_lts618 v5_metadir v5_bs64k v5_sect8k v5_nrext64_upgraded v5_wrapped_log)
DIRTY=(v5_dirty_log v5_dirty_churn v5_dirty_idle v5_dirty_kernel_update v5_dirty_wrapped v5_dirty_torn v5_dirty_parent)
# Refused at mount: a v4 volume with a dirty log, ascii-ci name folding, and the
# realtime layouts (only a superblock's worth of each is kept).
REFUSED=(v4_dirty_log v5_asciici_reject v4_asciici_reject v5_rtgroups_reject v5_zoned_reject)

for name in "${CLEAN[@]}" "${DIRTY[@]}" "${REFUSED[@]}"; do
    cp "$FIX/$name.img.zst" "$HERE/xfs-$name.img.zst"
done

python3 - "$HERE" "$FIX" "${CLEAN[*]}" "${DIRTY[*]}" <<'PY'
import hashlib, os, sys

here, fix, clean, dirty = sys.argv[1:]


def sha(data):
    return hashlib.sha256(data).hexdigest()


def fragments(tag):
    # lamxfs's fragments(): block i of 40 holds "<tag>-block-NNN-pad" at offset
    # 8192 * i, with a hole between, so the file ends 18 bytes into block 78.
    data = bytearray(8192 * 39 + 4096)
    for i in range(40):
        text = f"{tag}-block-{i:03d}-pad".encode()
        data[8192 * i : 8192 * i + len(text)] = text
    return bytes(data[: 8192 * 39 + len(b"frag-block-039-pad")])


# The staged tree, from lamxfs's regenerate.sh stage().
pattern = b"lamxfs-extent-pattern-0123456789abcdef\n"
bigfile = (pattern * (2097152 // len(pattern) + 1))[:2097152]
sparse = b"HEAD" + b"\0" * (4194304 - 4) + b"TAIL"
long_target = "deliberately-long-symlink-target-overflowing-shortform-into-a-remote-extent-block-" + "a" * 77
base_files = {
    "/boot/vmlinuz-6.1.0-test": b"VMLINUZ-CONTENT-12345\n",
    "/boot/os-release": b'NAME="Rocky Linux"\nVERSION="9.3"\n',
    "/boot/loader/entries/rocky.conf": b"title Rocky\nlinux /vmlinuz-6.1.0-test\ninitrd /initramfs-6.1.0.img\n",
    "/boot/bigfile": bigfile,
    "/boot/sparse": sparse,
    "/boot/fragmented": fragments("frag"),
}
for i in range(1, 201):
    base_files[f"/boot/grub2/file-{i}"] = f"k{i:03d}\n".encode()
base_links = {"/boot/vmlinuz": "vmlinuz-6.1.0-test", "/boot/longlink": long_target}
base_dirs = ["/boot", "/boot/grub2", "/boot/loader", "/boot/loader/entries"]

# The sums lamxfs recorded for the files it hashes must be the ones the recipe gives.
recorded = {}
for line in open(os.path.join(fix, "MANIFEST"), encoding="utf-8"):
    if line.startswith("#") or not line.strip():
        continue
    image, path, digest = line.strip().split("|")
    recorded.setdefault(image, {})[path] = digest
for image, entries in recorded.items():
    for path, digest in entries.items():
        known = base_files.get(path) or (fragments("late") if path == "/boot/fragmented-late" else None)
        assert known is not None and sha(known) == digest, (image, path)


def write(name, rows):
    with open(os.path.join(here, f"xfs-{name}.tsv"), "w", encoding="utf-8") as out:
        out.write("# type\tpath\tsize\tsha256 (files) or target (symlinks)\n")
        for kind, path, size, extra in sorted(rows, key=lambda r: r[1]):
            out.write(f"{kind}\t{path}\t{size}\t{extra}\n")


def base_rows():
    rows = [("d", d, "-", "-") for d in base_dirs]
    rows += [("f", p, str(len(b)), sha(b)) for p, b in base_files.items()]
    rows += [("l", p, "-", t) for p, t in base_links.items()]
    return rows


for name in clean.split():
    rows = base_rows()
    if name == "v5_nrext64_upgraded":
        late = fragments("late")
        rows.append(("f", "/boot/fragmented-late", str(len(late)), sha(late)))
    write(name, rows)

# Linux's listing after replay: d PATH, f PATH SIZE SHA256, l PATH TARGET, o PATH.
for name in dirty.split():
    rows = []
    for line in open(os.path.join(fix, f"{name}.tree"), encoding="utf-8"):
        line = line.rstrip("\n")
        kind, rest = line[0], line[2:]
        if kind == "d":
            rows.append(("d", rest, "-", "-"))
        elif kind == "f":
            path, size, digest = rest.rsplit(" ", 2)
            rows.append(("f", path, size, digest))
        elif kind == "l":
            path, target = rest.split(" ", 1)
            rows.append(("l", path, "-", target))
        else:
            rows.append(("o", rest, "-", "-"))
    write(name, rows)
PY

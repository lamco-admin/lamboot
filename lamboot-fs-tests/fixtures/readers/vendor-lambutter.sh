#!/usr/bin/env bash
# Vendors btrfs images from the lambutter repository and converts each image's
# expected.json into a manifest in the format the reader tests read.
#
# lambutter's build.sh makes each image from a source tree and records the
# SHA-256 of every file in that tree, so the expectation comes from the sources
# and not from any reader. The json has no sizes: a file's hash covers its whole
# length, so the manifest records "-" for the size.
#
# Requires: python3. Usage: ./vendor-lambutter.sh [path/to/lambutter]
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LAMBUTTER="${1:-$HOME/lambutter}"
DATA="$LAMBUTTER/tests/fixtures/data"

# f1 to f4: one tree under each compression. f10: a directory spanning several
# leaves. f11: LZO with segment padding. f12: subvolumes, one of them nested.
# f15: fscrypt markers, which the reader must refuse.
NAMES=(f1_single_uncompressed f2_single_zstd f3_single_zlib f4_single_lzo f10_multi_leaf f11_lzo_segments f12_subvolumes f15_fscrypt_markers)

for name in "${NAMES[@]}"; do
    cp "$DATA/$name.img.zst" "$HERE/btrfs-$name.img.zst"
    printf '%-34s %8d bytes\n' "btrfs-$name" "$(stat -c %s "$HERE/btrfs-$name.img.zst")"
done

python3 - "$HERE" "$DATA" "${NAMES[@]}" <<'PY'
import hashlib, json, os, sys

here, data, *names = sys.argv[1:]


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


for name in names:
    expected = json.load(open(os.path.join(data, f"{name}.expected.json")))
    files = dict(expected.get("files", {}))
    dirs = set(expected.get("dirs", []))
    dirs |= set(expected.get("subvols", {})) | set(expected.get("empty_dirs", []))
    dirs.discard("/")
    note = ""

    if name == "f10_multi_leaf":
        # The json keeps only the first and last of the 150 entries. build.sh makes
        # entries 1 to 300 from one printf template and deletes the even ones, so
        # the odd ones remain, each with a content that follows from its number.
        for i in range(1, 301, 2):
            files[f"/entries/e{i:03d}.conf"] = sha(
                f"title Entry {i}\nversion 6.{i}.0\nlinux /vmlinuz-6.{i}.0\n"
            )
        for end in (1, 299):
            assert files[f"/entries/e{end:03d}.conf"] == expected["files"][f"/entries/e{end:03d}.conf"], end
        dirs.add("/entries")

    default_subvol = expected.get("default_subvol")
    if default_subvol is not None:
        # The reader roots at the filesystem's default subvolume, as a mount
        # does, so the expected tree is that subvolume's view of the tree: its
        # path is stripped, and what lies outside it isn't reachable.
        prefix = next(p for p, sid in expected["subvols"].items() if sid == default_subvol)
        inside = lambda p: p.startswith(prefix + "/")
        files = {p[len(prefix):]: h for p, h in files.items() if inside(p)}
        dirs = {p[len(prefix):] for p in dirs if inside(p)}
        note = f"# Rooted at the default subvolume ({prefix}, id {default_subvol}).\n"

    # Every directory above a file or a directory is in the tree.
    for path in list(files) + list(dirs):
        parts = path.strip("/").split("/")[:-1]
        for i in range(1, len(parts) + 1):
            dirs.add("/" + "/".join(parts[:i]))
    rows = [("d", d, "-", "-") for d in dirs] + [("f", p, "-", h) for p, h in files.items()]
    with open(os.path.join(here, f"btrfs-{name}.tsv"), "w", encoding="utf-8") as out:
        out.write("# type\tpath\tsize\tsha256 (files) or target (symlinks)\n" + note)
        for kind, path, size, extra in sorted(rows, key=lambda r: r[1]):
            out.write(f"{kind}\t{path}\t{size}\t{extra}\n")
PY

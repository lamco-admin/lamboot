#!/bin/bash
# Vendors ZFS pool images from the lamzfs repository and writes the expected tree
# of each as a manifest in the format the reader tests read, plus zfs-index.tsv
# naming each pool, its boot dataset and its members.
#
# lamzfs built each pool with the OpenZFS tools, mounted it and recorded the
# SHA-256 of every file it saw, so the expectation comes from OpenZFS and not from
# any reader here. The two JSON manifests it keeps (MANIFEST.json for the plain
# topologies, INSTALLER-MANIFEST.json for the installer layouts) list the files.
# They don't list symlinks or empty directories, so those come from the staging
# step of the script that built each group (regen.sh and regen-installer.sh).
#
# Requires: python3. Usage: ./vendor-lamzfs.sh [path/to/lamzfs]
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LAMZFS="${1:-$HOME/lamzfs}"
FIX="$LAMZFS/tests/fixtures"

# single_gzip: one gzip-compressed disk. mirror_lz4: two members, both read.
# proxmox_rpool: the Proxmox root layout with the boot dataset below ROOT/pve-1.
# encrypted_sibling: a readable boot dataset beside an encrypted one.
# refuse_stripe: two top-level vdevs, which must be refused.
python3 - "$HERE" "$FIX" single_gzip mirror_lz4 proxmox_rpool encrypted_sibling refuse_stripe <<'PY'
import json, os, shutil, sys

here, fix, *names = sys.argv[1:]
entries = {}
# Staged by regen.sh: empty directories EFI and empty.d, and vmlinuz as a link.
# Staged by regen-installer.sh: vmlinuz as a link to the 6.12 kernel.
extras = {
    "MANIFEST.json": {
        "dirs": ["/EFI", "/empty.d"],
        "links": {"/vmlinuz": "vmlinuz-6.1.0-test"},
    },
    "INSTALLER-MANIFEST.json": {"dirs": [], "links": {"/vmlinuz": "vmlinuz-6.12.0-test"}},
}
for manifest in ("MANIFEST.json", "INSTALLER-MANIFEST.json"):
    for entry in json.load(open(os.path.join(fix, manifest)))["fixtures"]:
        entry["extras"] = extras[manifest]
        entries[entry["name"]] = entry

index = []
for name in names:
    entry = entries[name]
    members = entry["members"]
    for member in members:
        shutil.copy(os.path.join(fix, member), os.path.join(here, f"zfs-{member}"))
    rows = [(f["path"], f["sha256"]) for f in entry["files"]]
    dirs = set()
    for path, _ in rows:
        parts = path.strip("/").split("/")[:-1]
        for i in range(1, len(parts) + 1):
            dirs.add("/" + "/".join(parts[:i]))
    dirs |= set(entry["extras"]["dirs"])
    with open(os.path.join(here, f"zfs-{name}.tsv"), "w", encoding="utf-8") as out:
        out.write("# type\tpath\tsize\tsha256 (files) or target (symlinks)\n")
        for path in sorted(dirs):
            out.write(f"d\t{path}\t-\t-\n")
        for path, digest in sorted(rows):
            out.write(f"f\t{path}\t-\t{digest}\n")
        for path, target in sorted(entry["extras"]["links"].items()):
            out.write(f"l\t{path}\t-\t{target}\n")
    expect = entry.get("expect", "read")
    stems = ",".join(m.removesuffix(".img.zst") for m in members)
    index.append((name, entry["pool"], entry["dataset"], expect, stems))

with open(os.path.join(here, "zfs-index.tsv"), "w", encoding="utf-8") as out:
    out.write("# name\tpool\tdataset\texpect\tmembers (image stems)\n")
    for row in index:
        out.write("\t".join(row) + "\n")
PY

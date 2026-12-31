#!/usr/bin/env python3
"""Cut the power after every write of a recorded boot, and check the ESP.

usage: replay.py BEFORE.img WRITES.log

BEFORE.img is the ESP as the boot found it and WRITES.log is QEMU's blklogwrites
record of that boot (the dm-log-writes format). Every prefix of the record is a
disk as a power cut could leave it. Exit 1 if any of them lost a file.
"""

import json
import shutil
import struct
import subprocess
import sys

MAGIC = 0x6A736677736872
FLAG_DISCARD = 1 << 2
REPORTS = "EFI/LamBoot/reports"


def writes(path):
    with open(path, "rb") as log:
        magic, _version, count, sector = struct.unpack("<QQQI", log.read(28))
        if magic != MAGIC:
            sys.exit(f"{path}: not a blklogwrites record")
        log.seek(sector)
        for _ in range(count):
            head = log.read(sector)
            start, length, flags, _data_len = struct.unpack("<QQQQ", head[:32])
            data = b""
            if length and not flags & FLAG_DISCARD:
                data = log.read(length * sector)
            if data:
                yield start * sector, data


def mtools(image, *args):
    return subprocess.run(
        [args[0], "-i", image, *args[1:]], capture_output=True, check=False
    )


def read(image, name):
    # mtype exits 1 over any half-allocated file on the volume, after printing
    # this one in full, so what it printed is what's checked.
    return mtools(image, "mtype", f"::/{name}").stdout or None


def entries(image):
    out = mtools(image, "mdir", "-b", "::/loader/entries")
    names = out.stdout.decode(errors="replace").split()
    return [n.removeprefix("::/") for n in names if n.endswith(".conf")]


def whole_json(data):
    try:
        json.loads(data)
        return True
    except (TypeError, ValueError):
        return False


def check(image, before):
    """The names of what this disk has lost."""
    lost = []
    if not any(
        whole_json(read(image, f"{REPORTS}/{n}"))
        for n in ("boot.json", "boot.json.new")
    ):
        lost.append("boot.json")
    logs = [read(image, f"{REPORTS}/{n}") for n in ("boot.log", "boot.log.new")]
    if not any(log and log.startswith(b"=== LamBoot") for log in logs):
        lost.append("boot.log")
    trust = read(image, "loader/boot-trust.log")
    if trust is None or not trust.startswith(before["trust"]):
        lost.append("boot-trust.log")
    found = entries(image)
    if len(found) != 1 or read(image, found[0]) != before["entry"]:
        lost.append("BLS entry" if len(found) < 2 else "BLS entry doubled")
    return lost


def main():
    source, record = sys.argv[1], sys.argv[2]
    image = record + ".replay.img"
    shutil.copyfile(source, image)
    before = {
        "trust": read(image, "loader/boot-trust.log"),
        "entry": read(image, entries(image)[0]),
    }
    if before["trust"] is None or check(image, before):
        sys.exit(f"the disk before the boot is already broken: {check(image, before)}")
    states = 0
    broken = {}
    with open(image, "r+b") as disk:
        for offset, data in writes(record):
            disk.seek(offset)
            disk.write(data)
            disk.flush()
            states += 1
            for name in check(image, before):
                broken[name] = broken.get(name, 0) + 1
    final = entries(image)
    print(f"{states} cuts; entry after the boot: {', '.join(final)}")
    for name in ("boot.json", "boot.log", "boot-trust.log", "BLS entry", "BLS entry doubled"):
        print(f"  {name}: lost at {broken.get(name, 0)} cuts")
    sys.exit(1 if broken else 0)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""md-member.py OUT DATA METADATA EVENTS NUMBER

Write DATA, a filesystem image, to OUT as member NUMBER of a two-disk md RAID1.
For the start scenarios: mdadm needs root and block devices. METADATA is 1.2
(superblock at 4 KiB, data at 1 MiB) or 1.0 (superblock after the data). EVENTS
is the array's event count, which tells a half that dropped out from the other.
"""

import os
import struct
import sys

MIB = 1 << 20
SPARE = 0xFFFF


def main():
    out, data, metadata, events, number = sys.argv[1:]
    size = os.path.getsize(data)
    if size % MIB:
        sys.exit(f"{data} isn't a multiple of 1 MiB")
    total = size + MIB
    start, place = {"1.2": (MIB, 4096), "1.0": (0, total - 8192)}[metadata]

    # struct mdp_superblock_1 with room for 128 roles
    block = bytearray(4096)
    struct.pack_into("<III4x16s32s", block, 0, 0xA92B4EFC, 1, 0, b"lamboot-mirror-1", b"ci:boot")
    struct.pack_into("<IIQII", block, 72, 1, 0, size // 512, 0, 2)
    struct.pack_into("<QQQ", block, 128, start // 512, size // 512, place // 512)
    struct.pack_into("<I", block, 160, int(number))
    struct.pack_into("<QQ", block, 200, int(events), 2**64 - 1)
    struct.pack_into("<I", block, 220, 128)
    struct.pack_into("<128H", block, 256, 0, 1, *[SPARE] * 126)
    words = sum(struct.unpack_from("<128I", block))
    struct.pack_into("<I", block, 216, ((words & 0xFFFFFFFF) + (words >> 32)) & 0xFFFFFFFF)

    with open(out, "wb") as member, open(data, "rb") as filesystem:
        member.truncate(total)
        member.seek(start)
        while chunk := filesystem.read(MIB):
            member.write(chunk)
        member.seek(place)
        member.write(block)


main()

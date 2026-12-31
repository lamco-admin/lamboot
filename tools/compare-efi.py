#!/usr/bin/env python3
"""Check that a released .efi is a rebuilt one plus signatures and .sbat.

    tools/compare-efi.py REBUILT RELEASED [--sbat packaging/sbat.csv --version X.Y.Z]

REBUILT is the unsigned program cargo made. RELEASED is either the same file,
which must then match byte for byte, or a signed one. Signing adds a
certificate table and, before that, a .sbat section; they change a few header
fields. Everything else has to be the rebuilt program's: Every other header
field, every section, and nothing hidden in the header padding, between the
sections or after them. So no signing tool has to be reproduced, and none of
the tools that signed the release is needed here.

Exit 0 when it holds, 1 with the differences when it doesn't.
"""

import argparse
import struct
import sys
from pathlib import Path

# Optional header (PE32+) offsets that signing and adding a section rewrite.
SIZE_OF_INITIALIZED_DATA = 8
SIZE_OF_IMAGE = 56
CHECKSUM = 64
DIRECTORIES = 112
SECURITY_DIRECTORY = 4
READ_ONLY_DATA = 0x40000040


class Pe:
    def __init__(self, data):
        self.data = data
        self.pe = struct.unpack_from("<I", data, 0x3C)[0]
        if data[self.pe:self.pe + 4] != b"PE\0\0":
            raise ValueError("not a PE file")
        self.count = struct.unpack_from("<H", data, self.pe + 6)[0]
        self.opt_size = struct.unpack_from("<H", data, self.pe + 20)[0]
        self.opt = self.pe + 24
        if struct.unpack_from("<H", data, self.opt)[0] != 0x20B:
            raise ValueError("not a PE32+ file")
        self.section_table = self.opt + self.opt_size
        self.alignment = struct.unpack_from("<I", data, self.opt + 32)[0]
        self.image_size = struct.unpack_from("<I", data, self.opt + SIZE_OF_IMAGE)[0]
        self.header_size = struct.unpack_from("<I", data, self.opt + 60)[0]
        security = self.opt + DIRECTORIES + 8 * SECURITY_DIRECTORY
        self.cert_offset, self.cert_size = struct.unpack_from("<II", data, security)
        self.sections = []
        for i in range(self.count):
            at = self.section_table + 40 * i
            vsize, va, rsize, rptr = struct.unpack_from("<IIII", data, at + 8)
            raw = data[rptr:rptr + rsize]
            if len(raw) != rsize:
                raise ValueError("a section runs past the end of the file")
            self.sections.append({
                "name": data[at:at + 8].rstrip(b"\0").decode("ascii", "replace"),
                "vsize": vsize, "va": va, "rsize": rsize, "rptr": rptr, "raw": raw,
                # Relocation and line number fields, then the characteristics.
                "rest": data[at + 24:at + 40],
                "flags": struct.unpack_from("<I", data, at + 36)[0],
            })

    def fixed_headers(self):
        """The headers with the fields signing may rewrite blanked."""
        head = bytearray(self.data[:self.section_table])
        blank = [(self.pe + 6, 2),
                 (self.opt + SIZE_OF_INITIALIZED_DATA, 4),
                 (self.opt + SIZE_OF_IMAGE, 4),
                 (self.opt + CHECKSUM, 4),
                 (self.opt + DIRECTORIES + 8 * SECURITY_DIRECTORY, 8)]
        for at, size in blank:
            head[at:at + size] = bytes(size)
        return bytes(head)

    def stray_bytes(self):
        """What's outside the headers, the sections and the certificate table."""
        covered = [(0, self.section_table + 40 * self.count)]
        covered += [(s["rptr"], s["rptr"] + s["rsize"]) for s in self.sections if s["rsize"]]
        if self.cert_size:
            covered.append((self.cert_offset, self.cert_offset + self.cert_size))
        end = 0
        for start, stop in sorted(covered):
            if any(self.data[end:start]):
                return f"non-zero bytes at {end:#x}, outside every section"
            end = max(end, stop)
        if any(self.data[end:]):
            return f"data appended at {end:#x}"
        return None


def differences(rebuilt, released, sbat, version):
    a, b = Pe(rebuilt), Pe(released)
    found = []
    if a.cert_size:
        found.append("the rebuilt program is signed; compare against an unsigned build")
    if a.fixed_headers() != b.fixed_headers():
        found.append("the headers differ")

    added = [s for s in b.sections if s["name"] == ".sbat"]
    kept = [s for s in b.sections if s["name"] != ".sbat"]
    if [s["name"] for s in kept] != [s["name"] for s in a.sections]:
        found.append(f"the sections differ: {[s['name'] for s in a.sections]} rebuilt, "
                     f"{[s['name'] for s in b.sections]} released")
    else:
        for x, y in zip(a.sections, kept):
            for field in ("vsize", "va", "rsize", "rest"):
                if x[field] != y[field]:
                    found.append(f"section {x['name']}: {field} differs")
            used = x["vsize"]
            if x["raw"][:used] != y["raw"][:used]:
                found.append(f"section {x['name']}: the contents differ")
            # llvm-objcopy, which adds .sbat, rewrites the padding after a code
            # section as 0xCC where the linker left zeros (aarch64). Padding may
            # be either, and nothing else.
            padding = y["raw"][used:]
            if padding != x["raw"][used:] and padding.strip(b"\xcc") and padding.strip(b"\0"):
                found.append(f"section {x['name']}: the padding holds data")

    if len(added) != 1:
        found.append(f"expected one .sbat section in a signed program, found {len(added)}")
    else:
        s = added[0]
        if s["flags"] != READ_ONLY_DATA:
            found.append(f".sbat isn't read-only data (characteristics {s['flags']:#x})")
        if any(s["va"] < o["va"] + max(o["vsize"], o["rsize"]) and o["va"] < s["va"] + s["vsize"]
               for o in kept):
            found.append(".sbat is mapped over another section")
        content = s["raw"].rstrip(b"\0")
        if sbat is not None:
            if content != sbat.rstrip(b"\0"):
                found.append(".sbat isn't the checkout's packaging/sbat.csv")
        elif f",lamboot,{version},".encode() not in content:
            found.append(f".sbat has no lamboot entry for {version}")

    end = max(s["va"] + s["vsize"] for s in b.sections)
    wanted = (end + b.alignment - 1) // b.alignment * b.alignment
    if b.image_size != wanted:
        found.append(f"SizeOfImage is {b.image_size:#x}, the sections end at {wanted:#x}")
    if not b.cert_size:
        found.append("the program differs from the rebuilt one and isn't signed")
    elif b.cert_offset + b.cert_size > len(released):
        found.append("the certificate table runs past the end of the file")
    stray = b.stray_bytes()
    if stray:
        found.append(stray)
    return found


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("rebuilt", type=Path)
    ap.add_argument("released", type=Path)
    ap.add_argument("--sbat", type=Path, help="the .sbat the release should carry")
    ap.add_argument("--version", help="without --sbat: the LamBoot version .sbat must name")
    args = ap.parse_args()

    rebuilt, released = args.rebuilt.read_bytes(), args.released.read_bytes()
    if rebuilt == released:
        return 0
    sbat = args.sbat.read_bytes() if args.sbat else None
    try:
        found = differences(rebuilt, released, sbat, args.version)
    except (ValueError, struct.error) as e:
        found = [str(e)]
    for line in found:
        print(f"  {line}")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())

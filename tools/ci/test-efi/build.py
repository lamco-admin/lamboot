#!/usr/bin/env python3
"""Build test-app.c into a PE/COFF UEFI image with gcc and nothing else.

usage: build.py OUT [--driver] [-DNAME[=VALUE]]...

The code is position independent, so it's linked as a flat image and wrapped
in a PE header without base relocations. x86_64 only.
"""
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

RVA = 0x1000
# The .bss goes into the image, hence the byte after it.
SCRIPT = """
ENTRY(efi_main)
SECTIONS {
    . = 0x1000;
    .image : { *(.text.entry) *(.text*) *(.rodata*) *(.data*) *(.got*) *(.bss*) *(COMMON) BYTE(0) }
    /DISCARD/ : { *(.note*) *(.comment) *(.eh_frame) }
}
"""


def link(defines, scratch):
    script = scratch / "image.ld"
    script.write_text(SCRIPT)
    out = scratch / "image.bin"
    source = Path(__file__).with_name("test-app.c")
    subprocess.run(
        ["gcc", "-Os", "-Wall", "-Werror", "-ffreestanding", "-fpie", "-fvisibility=hidden", "-fshort-wchar",
         "-mno-red-zone", "-mgeneral-regs-only", "-fno-stack-protector", "-fno-asynchronous-unwind-tables",
         "-fcf-protection=none", "-fno-builtin", "-nostdlib", "-static", "-Wl,--build-id=none",
         f"-Wl,-T,{script}", "-Wl,--oformat=binary", *defines, str(source), "-o", str(out)],
        check=True,
    )
    return out.read_bytes()


def wrap(code, subsystem):
    size = (len(code) + 0x1FF) & ~0x1FF
    image_size = RVA + ((len(code) + 0xFFF) & ~0xFFF)
    dos = b"MZ".ljust(0x3C, b"\0") + struct.pack("<I", 0x40)
    coff = b"PE\0\0" + struct.pack("<HHIIIHH", 0x8664, 1, 0, 0, 0, 240, 0x0022)
    optional = struct.pack(
        "<HBBIIIIIQIIHHHHHHIIIIHHQQQQII", 0x20B, 0, 0, size, 0, 0, RVA, RVA, 0x10000000, 0x1000, 0x200,
        0, 0, 0, 0, 0, 0, 0, image_size, 0x200, 0, subsystem, 0, 0x100000, 0x1000, 0x100000, 0x1000, 0, 16,
    ) + bytes(16 * 8)
    section = b".text\0\0\0" + struct.pack("<IIIIIIHHI", len(code), RVA, size, 0x200, 0, 0, 0, 0, 0xE0000020)
    return (dos + coff + optional + section).ljust(0x200, b"\0") + code.ljust(size, b"\0")


def main():
    out, rest = Path(sys.argv[1]), sys.argv[2:]
    driver = "--driver" in rest
    defines = [a for a in rest if a != "--driver"] + (["-DDRIVER"] if driver else [])
    with tempfile.TemporaryDirectory(dir=out.parent) as scratch:
        # EFI application, or EFI boot service driver
        out.write_bytes(wrap(link(defines, Path(scratch)), 11 if driver else 10))


main()

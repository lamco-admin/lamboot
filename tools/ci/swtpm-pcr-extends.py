#!/usr/bin/env python3
"""List the PCR extends in an swtpm log, and replay them into SHA-256 PCR values.

usage: tools/ci/swtpm-pcr-extends.py SWTPM.LOG

swtpm started with `--log file=SWTPM.LOG,level=20` records every command the
machine sends it. The PCRs themselves are volatile and gone once QEMU exits,
and swtpm can't serve a second client while QEMU holds the machine's channel,
so the extends in the log are what a measurement check can read. Prints one
`extend PCR DIGEST` line per SHA-256 TPM2_PCR_Extend, then `pcr N VALUE` for
each PCR touched, the value those extends add up to from an all-zero start.
"""
import hashlib
import re
import struct
import sys

TPM2_PCR_EXTEND = 0x182
ALG_SHA256 = 0x000B
DIGEST_SIZES = {0x0004: 20, 0x000B: 32, 0x000C: 48, 0x000D: 64}


def commands(path):
    """Yield each command buffer the machine sent, as bytes."""
    buf = None
    for line in open(path, errors="replace"):
        line = line.strip()
        if line.startswith("SWTPM_IO_Read:"):
            if buf:
                yield bytes(buf)
            buf = bytearray()
        elif buf is not None and re.fullmatch(r"([0-9A-F]{2} ?)+", line):
            buf.extend(bytes.fromhex(line))
        elif buf is not None:
            yield bytes(buf)
            buf = None
    if buf:
        yield bytes(buf)


def extends(cmd):
    """The (pcr, sha256 digest) pairs in one TPM2_PCR_Extend, if it is one."""
    if len(cmd) < 22:
        return
    tag, size, code = struct.unpack(">HII", cmd[:10])
    if code != TPM2_PCR_EXTEND or tag != 0x8002 or size != len(cmd):
        return
    pcr, auth_size = struct.unpack(">II", cmd[10:18])
    at = 18 + auth_size
    (count,) = struct.unpack(">I", cmd[at : at + 4])
    at += 4
    for _ in range(count):
        (alg,) = struct.unpack(">H", cmd[at : at + 2])
        n = DIGEST_SIZES[alg]
        if alg == ALG_SHA256:
            yield pcr, cmd[at + 2 : at + 2 + n]
        at += 2 + n


def main():
    values = {}
    for cmd in commands(sys.argv[1]):
        for pcr, digest in extends(cmd):
            print(f"extend {pcr} {digest.hex()}")
            values[pcr] = hashlib.sha256(values.get(pcr, bytes(32)) + digest).digest()
    for pcr in sorted(values):
        print(f"pcr {pcr} {values[pcr].hex()}")


main()

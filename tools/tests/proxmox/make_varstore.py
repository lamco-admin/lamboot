#!/usr/bin/python3 -I
"""Build EDK II variable stores for the monitor's tests.

    make_varstore.py OUT SPEC [SPEC...]

SPEC is NAME=HEX[:STATE[:GUID]]: STATE is the header state byte in hex (3f
added, default; 3e in deleted transition; 7f header only; fd deleted) and GUID
is `lamboot` (default) or `other`. Variables are written in the order given,
so a superseded copy can precede its replacement. The layout is the one
virt-firmware reads (and OVMF writes): a 0x48-byte firmware volume header, a
28-byte authenticated variable store header, then 60-byte variable headers,
names in UTF-16, data, 4-byte alignment. The free area is 0xFF, as flash is.

Options before OUT: --size N (file size, default 540672), --free-zero (pad with
zero bytes instead), --wrap-ffs (put the store behind a file-system volume).
"""

import struct
import sys
import uuid

NV_DATA = uuid.UUID("fff12b8d-7696-4c8b-a985-2747075b4f50").bytes_le
AUTH_VARS = uuid.UUID("aaf32c78-947b-439a-a180-2e144ec37792").bytes_le
FFS = uuid.UUID("8c8ce578-8a3d-4f1c-9935-896185c32dd3").bytes_le
LAMBOOT = uuid.UUID("4c414d42-4f4f-5400-0000-000000000001").bytes_le
OTHER = uuid.UUID("8be4df61-93ca-11d2-aa0d-00e098032b8c").bytes_le


def variable(name: str, data: bytes, state: int = 0x3F, guid: bytes = LAMBOOT) -> bytes:
    name_bytes = (name + "\0").encode("utf-16-le")
    blob = struct.pack("<HBxLQ", 0x55AA, state, 7, 0)
    blob += b"\0" * 16
    blob += struct.pack("<LLL", 0, len(name_bytes), len(data))
    blob += guid + name_bytes + data
    while len(blob) & 3:
        blob += b"\xff"
    return blob


def store(variables: list, size: int = 540672, free: bytes = b"\xff", wrap_ffs: bool = False) -> bytes:
    prefix = b""
    if wrap_ffs:
        prefix = b"\0" * 16 + FFS + struct.pack("<Q", 0x1000) + b"\0" * (0x1000 - 40)
    header_len = 0x48
    body = b"".join(variables)
    store_size = size - len(prefix) - header_len
    fv = b"\0" * 16 + NV_DATA + struct.pack("<QLLHHHxBLL", size - len(prefix), 0x4856465F, 0x4FEFF, header_len, 0, 0, 2, 0x84, 0x1000)
    fv += struct.pack("<LL", 0, 0)
    fv = fv.ljust(header_len, b"\0")
    auth = AUTH_VARS + struct.pack("<LBBHL", store_size, 0x5A, 0xFE, 0, 0)
    out = prefix + fv + auth + body
    if len(out) > size:
        raise SystemExit("variables don't fit the store")
    return out + free * (size - len(out))


def main(argv: list) -> None:
    size, free, wrap = 540672, b"\xff", False
    while argv and argv[0].startswith("--"):
        opt = argv.pop(0)
        if opt == "--size":
            size = int(argv.pop(0))
        elif opt == "--free-zero":
            free = b"\0"
        elif opt == "--wrap-ffs":
            wrap = True
        else:
            raise SystemExit(f"unknown option {opt}")
    out_path, specs = argv[0], argv[1:]
    variables = []
    for spec in specs:
        name, _, rest = spec.partition("=")
        parts = rest.split(":")
        data = bytes.fromhex(parts[0]) if parts[0] != "-" else b""
        state = int(parts[1], 16) if len(parts) > 1 and parts[1] else 0x3F
        guid = OTHER if len(parts) > 2 and parts[2] == "other" else LAMBOOT
        variables.append(variable(name, data, state, guid))
    with open(out_path, "wb") as f:
        f.write(store(variables, size, free, wrap))


if __name__ == "__main__":
    main(sys.argv[1:])

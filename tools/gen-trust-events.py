#!/usr/bin/env python3
"""Regenerate tools/lamboot_inspect/trust_events.json from lamboot-core's source.

The list is what lamboot-inspect reads as the trust-event vocabulary. The
emitted names come from core (every string literal given to ``TrustEvent::new``
outside comments and test modules); two curated inputs sit at the top of this
file because core cannot supply them: the names the spec designed but core never
emits, and the old names an April rename left in field logs.

    gen-trust-events.py            rewrite the list
    gen-trust-events.py --check    exit 1 when the committed list is stale
"""
from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

REPO = pathlib.Path(__file__).resolve().parent.parent
CORE_SRC = REPO / "lamboot-core" / "src"
DEFAULT_OUT = REPO / "tools" / "lamboot_inspect" / "trust_events.json"

SPEC_REF = "docs/specs/SPEC-NATIVE-TRUST-CHAIN.md section 6.1"

# Named by the spec as events and absent from lamboot-core/src. Per the 2026-12-24
# decision they stay as names inspect knows until core's owner decides, event by
# event, whether to emit them. The generator fails when core starts emitting one,
# so the entry moves out of this list on purpose.
RESERVED_BY_SPEC = (
    "tpm_absent",
    "shimlock_acquired",
    "shimlock_absent",
    "shim_retain_requested",
    "kernel_bytes_read",
    "initrd_registered",
)

# Renamed on 2026-04-23 (commit 6cd16ea) against the rule that renames are a
# major-version event. Logs written before the rename carry the old names.
ALIASES = {
    "driver_loaded": "legacy_driver_loaded",
    "driver_rejected": "legacy_driver_rejected",
}

# Written by the spec's stable vocabulary (section 6.3) and never emitted.
RESERVED_VERIFIED_VIA = (
    "shim_vendor",
    "shim_sbat_rejected",
    "shim_not_enrolled",
    "shim_absent_after_driver_load",
    "firmware_db_rejected",
    "sb_disabled",
)

_EVENT_CALL = re.compile(r'(?:TrustEvent|Self)::new\(\s*"([a-z0-9_]+)"')
_VIA_CONST = re.compile(r'pub const V_[A-Z0-9_]+:\s*&str\s*=\s*"([a-z0-9_]+)"')
_CHAR_LITERAL = re.compile(r"'(?:\\.[^']*|[^\\'])'")
_RAW_STRING_OPEN = re.compile(r'r(#*)"')
_VIA_LITERAL = re.compile(r'\.with_verified_via\(\s*"([a-z0-9_]+)"')


def strip_comments(source: str) -> str:
    """Blank Rust comments and cut the file at its first test module.

    Strings are tracked so a ``//`` inside a literal isn't taken for a comment.
    """
    out: list = []
    i, n = 0, len(source)
    while i < n:
        two = source[i:i + 2]
        c = source[i]
        if two == "//":
            while i < n and source[i] != "\n":
                i += 1
        elif two == "/*":
            depth = 1
            i += 2
            while i < n and depth:
                if source[i:i + 2] == "/*":
                    depth += 1
                    i += 2
                elif source[i:i + 2] == "*/":
                    depth -= 1
                    i += 2
                else:
                    i += 1
        elif c == "'" and (m := _CHAR_LITERAL.match(source, i)):
            out.append(m.group(0))
            i = m.end()
        elif c == "r" and (m := _RAW_STRING_OPEN.match(source, i)) and not (i and source[i - 1].isalnum()):
            close = '"' + "#" * len(m.group(1))
            end = source.find(close, m.end())
            end = n if end < 0 else end + len(close)
            out.append(source[i:end])
            i = end
        elif c == '"':
            j = i + 1
            while j < n and source[j] != '"':
                j += 2 if source[j] == "\\" else 1
            out.append(source[i:j + 1])
            i = j + 1
        else:
            out.append(c)
            i += 1
    text = "".join(out)
    cut = re.search(r"#\[cfg\(test\)\]", text)
    return text[:cut.start()] if cut else text


def event_names(source: str) -> list:
    return sorted(set(_EVENT_CALL.findall(strip_comments(source))))


def build_list(core_src: pathlib.Path) -> dict:
    files: dict = {}
    via: set = set()
    for path in sorted(core_src.glob("*.rs")):
        text = strip_comments(path.read_text(encoding="utf-8"))
        for name in set(_EVENT_CALL.findall(text)):
            files.setdefault(name, set()).add(path.name)
        via.update(_VIA_CONST.findall(text))
        via.update(_VIA_LITERAL.findall(text))

    emitted = sorted(files)
    clash = sorted(set(RESERVED_BY_SPEC) & set(emitted))
    if clash:
        raise SystemExit(
            f"core now emits {', '.join(clash)}: remove them from RESERVED_BY_SPEC in {pathlib.Path(__file__).name}"
        )
    for old, new in ALIASES.items():
        if new not in emitted:
            raise SystemExit(f"alias {old} -> {new}: core doesn't emit {new}")
        if old in emitted:
            raise SystemExit(f"alias {old}: core emits it again, so it is no longer an alias")
    stale_via = sorted(set(RESERVED_VERIFIED_VIA) & via)
    if stale_via:
        raise SystemExit(f"core now writes verified_via {', '.join(stale_via)}: update RESERVED_VERIFIED_VIA")

    return {
        "format": 1,
        "generated_by": "tools/gen-trust-events.py",
        "source": "lamboot-core/src",
        "events": {
            "emitted": emitted,
            "emitted_in": {name: sorted(files[name]) for name in emitted},
            "reserved_by_spec": [{"name": n, "spec": SPEC_REF} for n in RESERVED_BY_SPEC],
            "aliases": dict(sorted(ALIASES.items())),
        },
        "verified_via": {
            "emitted": sorted(via),
            "reserved_by_spec": list(RESERVED_VERIFIED_VIA),
        },
    }


def render(data: dict) -> str:
    return json.dumps(data, indent=2, sort_keys=True) + "\n"


def main(argv: "list | None" = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--core-src", type=pathlib.Path, default=CORE_SRC)
    parser.add_argument("--out", type=pathlib.Path, default=DEFAULT_OUT)
    parser.add_argument("--check", action="store_true", help="exit 1 if --out differs from a fresh build")
    args = parser.parse_args(argv)

    fresh = render(build_list(args.core_src))
    if args.check:
        current = args.out.read_text(encoding="utf-8") if args.out.exists() else ""
        if current != fresh:
            sys.stderr.write(f"{args.out} is stale: run tools/gen-trust-events.py\n")
            return 1
        return 0
    args.out.write_text(fresh, encoding="utf-8")
    sys.stdout.write(f"wrote {args.out}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())

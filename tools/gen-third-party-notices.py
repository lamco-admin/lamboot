#!/usr/bin/env python3
"""Write THIRD_PARTY_NOTICES.md from Cargo.lock.

The file carries the licence notices of every third-party crate linked into the
EFI binaries LamBoot ships. MIT asks for the copyright notice in every copy,
Apache-2.0 section 4(d) for the contents of a crate's NOTICE file, and MPL-2.0
section 3.2 for directions to the source, so a release that ships binaries
ships this file next to LICENSE-MIT and LICENSE-APACHE.

cargo-about (configured by about.toml) resolves the licences and finds each
crate's licence text, offline so the output depends on Cargo.lock alone. This
script groups identical texts, leaves out our own workspace crates, and appends
NOTICE files, which cargo-about doesn't collect.
It ends with the notice for the Terminus bitmap fonts, which come from no crate.

    tools/gen-third-party-notices.py           rewrite THIRD_PARTY_NOTICES.md
    tools/gen-third-party-notices.py --check   exit 1 if the file is stale
"""

import argparse
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "THIRD_PARTY_NOTICES.md"
FONT_LICENSE = ROOT / "lamboot-core" / "src" / "font_terminus.LICENSE"

HEADER = """\
# Third-party notices

LamBoot's own code is licensed MIT OR Apache-2.0 (see LICENSE-MIT and
LICENSE-APACHE). The LamBoot EFI binaries (lambootx64.efi, lambootaa64.efi and
the diagnostic modules) also contain the third-party Rust crates listed below,
each under the licence shown with it, and two third-party bitmap fonts described
at the end under Font data. The source of every crate is available
from crates.io at the address given next to it, which is also where to get the
source of the MPL-2.0 code.

This file is generated from Cargo.lock by tools/gen-third-party-notices.py.
"""


def run_json(cmd):
    out = subprocess.run(cmd, cwd=ROOT, check=True, capture_output=True, text=True)
    return json.loads(out.stdout)


def workspace_names():
    meta = run_json(["cargo", "metadata", "--no-deps", "--format-version", "1"])
    return {p["name"] for p in meta["packages"]}


def notice_files(manifest_path):
    crate_dir = Path(manifest_path).parent
    return sorted(p for p in crate_dir.iterdir()
                  if p.is_file() and p.name.upper().startswith("NOTICE"))


def without_layout(text):
    """The text with spaces at line ends and repeated blank lines taken out.

    A crate can hold two copies of its licence that differ only in those, and
    cargo-about takes the one the file system lists first. So the same lock file
    gave another result on another machine.
    """
    lines = []
    for line in text.strip().splitlines():
        line = line.rstrip()
        if line or (lines and lines[-1]):
            lines.append(line)
    return "\n".join(lines)


def render():
    about = run_json(["cargo", "about", "generate", "--workspace", "--locked",
                      "--offline", "--format", "json"])
    ours = workspace_names()

    crates = sorted(
        (c for c in about["crates"] if c["package"]["name"] not in ours),
        key=lambda c: (c["package"]["name"], c["package"]["version"]),
    )

    # cargo-about keeps one entry per (licence, crate file); crates whose
    # licence file has the same text share one block here.
    texts = {}
    for lic in about["licenses"]:
        users = sorted({(u["crate"]["name"], u["crate"]["version"])
                        for u in lic["used_by"]
                        if u["crate"]["name"] not in ours})
        if not users:
            continue
        key = (lic["id"], without_layout(lic["text"]))
        texts.setdefault(key, (lic["name"], set()))[1].update(users)

    lines = [HEADER, "## Crates", ""]
    for c in crates:
        p = c["package"]
        lines.append(f"- {p['name']} {p['version']} ({c['license']}): "
                     f"https://crates.io/crates/{p['name']}/{p['version']}")
    lines.append("")

    lines += ["## Licence texts", ""]
    for (spdx, text), (name, users) in sorted(
            texts.items(), key=lambda kv: (kv[0][0], sorted(kv[1][1]), kv[0][1])):
        used = ", ".join(f"{n} {v}" for n, v in sorted(users))
        lines += ["---", "", f"### {name} ({spdx})", "", f"Used by: {used}", "",
                  "```", text, "```", ""]

    notices = [(c["package"], f) for c in crates
               for f in notice_files(c["package"]["manifest_path"])]
    if notices:
        lines += ["## NOTICE files", ""]
        for pkg, path in notices:
            lines += ["---", "", f"### {pkg['name']} {pkg['version']}: {path.name}",
                      "", "```", path.read_text(encoding="utf-8").strip(), "```", ""]

    lines += ["## Font data", "",
              "The boot menu draws its text with two Terminus Bold bitmap fonts, compiled",
              "into the EFI binaries from lamboot-core/src/font_terminus_16.raw and",
              "font_terminus_32.raw. They are under the SIL Open Font License 1.1.", "",
              "```", FONT_LICENSE.read_text(encoding="utf-8").strip(), "```", ""]

    return "\n".join(lines).rstrip("\n") + "\n"


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--check", action="store_true",
                    help="exit 1 if THIRD_PARTY_NOTICES.md doesn't match Cargo.lock")
    args = ap.parse_args()

    text = render()
    if args.check:
        current = OUT.read_text(encoding="utf-8") if OUT.exists() else ""
        if current != text:
            print("THIRD_PARTY_NOTICES.md is stale: run tools/gen-third-party-notices.py "
                  "and commit the result", file=sys.stderr)
            return 1
        print("THIRD_PARTY_NOTICES.md matches Cargo.lock")
        return 0
    OUT.write_text(text, encoding="utf-8")
    print(f"wrote {OUT.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

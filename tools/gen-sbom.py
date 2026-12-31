#!/usr/bin/env python3
"""Write the component list (SBOM) of the EFI binaries in a release tree.

For every unsigned .efi under EFI/ it asks cargo which crates are linked into
that program on its target with the features it's built with, not everything in
Cargo.lock. Proc macros and build dependencies run on the build machine, so
they're listed as build tools and not as contents. The Rust standard library
crates and the two bitmap fonts, which no lockfile names, are added by hand.

    tools/gen-sbom.py --tree DIR --arch x86_64 --spdx OUT [--cyclonedx OUT]

The compiler it names is the one build.sh recorded in dist/rustc-version, not
whichever is installed now, and the /rustc/<commit>/ paths the binaries carry
have to agree with it.

DIR is a tarball's staging tree (it holds EFI/LamBoot), --arch the tarball's
architecture: The modules carry no architecture in their names. The output
depends on the checkout, the toolchain, the binaries and SOURCE_DATE_EPOCH
alone, so it reproduces with them.
"""

import argparse
import datetime
import hashlib
import json
import os
import re
import subprocess
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CRATES_IO = "registry+https://github.com/rust-lang/crates.io-index"
LOADERS = {"lambootx64.efi": "x86_64", "lambootaa64.efi": "aarch64"}
MODULES = ("nvme-diag", "mem-quick", "pci-inventory", "diag-shell")


def output(*cmd):
    return subprocess.run(cmd, cwd=ROOT, check=True, capture_output=True, text=True).stdout


def binaries(tree, arch):
    """(path in tree, crate, target) of every unsigned program LamBoot built."""
    found = []
    for path in sorted((tree / "EFI" / "LamBoot").rglob("*.efi")):
        name = path.name
        if name.endswith("-signed.efi"):
            continue
        rel = path.relative_to(tree).as_posix()
        if name in LOADERS:
            found.append((path, rel, "lamboot-core", f"{LOADERS[name]}-unknown-uefi"))
        elif path.stem in MODULES and path.parent.name == "modules":
            found.append((path, rel, path.stem, f"{arch}-unknown-uefi"))
        else:
            sys.exit(f"gen-sbom: {rel} is a program this script knows no source for")
    if not found:
        sys.exit(f"gen-sbom: no .efi files under {tree}/EFI/LamBoot")
    return found


def tree_edges(crate, target, kinds):
    """The packages cargo builds for CRATE on TARGET, as (name, version) keys,
    and who depends on whom."""
    text = output("cargo", "tree", "--locked", "-p", crate, "--target", target,
                  "-e", kinds, "--prefix", "depth", "--format", "\t{p}")
    nodes, edges, stack = set(), set(), []
    for line in text.splitlines():
        m = re.match(r"^(\d+)\t(\S+) v(\S+)", line)
        if not m:
            continue
        depth, key = int(m[1]), (m[2], m[3])
        del stack[depth:]
        if stack:
            edges.add((stack[-1], key))
        stack.append(key)
        nodes.add(key)
    return nodes, edges


def package_table(target):
    meta = json.loads(output("cargo", "metadata", "--locked", "--format-version", "1",
                             "--filter-platform", target))
    lock = tomllib.loads((ROOT / "Cargo.lock").read_text(encoding="utf-8"))
    sums = {(p["name"], p["version"]): p.get("checksum") for p in lock["package"]}
    table = {}
    for p in meta["packages"]:
        key = (p["name"], p["version"])
        license_ = p["license"] or "NOASSERTION"
        table[key] = {
            "name": p["name"],
            "version": p["version"],
            # Cargo's old "A/B" spelling isn't a licence expression.
            "license": re.sub(r"\s*/\s*", " OR ", license_),
            "checksum": sums.get(key),
            "source": p["source"],
        }
    return table


def toolchain(record):
    """Release and commit of the compiler that built, from `rustc -vV` as
    build.sh saved it."""
    try:
        text = record.read_text(encoding="utf-8")
    except OSError:
        sys.exit(f"gen-sbom: {record} is missing; build with ./build.sh, which writes it")
    fields = dict(line.split(": ", 1) for line in text.splitlines() if ": " in line)
    release, commit = fields.get("release"), fields.get("commit-hash", "")
    if not release or not re.fullmatch(r"[0-9a-f]{40}", commit):
        sys.exit(f"gen-sbom: {record} names no compiler release and commit")
    return release, commit


def check_compiler(tree, commit):
    """The standard library's source paths are compiled into the programs, so
    a loader built by another compiler than the recorded one shows it."""
    for path in sorted((tree / "EFI" / "LamBoot").rglob("*.efi")):
        found = {m.decode() for m in re.findall(rb"/rustc/([0-9a-f]{40})/", path.read_bytes())}
        rel = path.relative_to(tree).as_posix()
        if found - {commit}:
            sys.exit(f"gen-sbom: {rel} was built by rustc {', '.join(sorted(found - {commit}))}, "
                     f"the record says {commit}; rebuild with ./build.sh")
        if path.name.startswith("lamboot") and not found:
            sys.exit(f"gen-sbom: {rel} names no compiler, so the record can't be checked")


def extra_components(release, commit):
    """What's in the programs and in no lockfile."""
    std = {"name": "rust-standard-library", "version": release,
           "license": "(MIT OR Apache-2.0) AND Apache-2.0 WITH LLVM-exception",
           "download": f"https://github.com/rust-lang/rust/tree/{commit}",
           "purl": f"pkg:github/rust-lang/rust@{commit}",
           "comment": "core, alloc and compiler_builtins as shipped with the toolchain"}
    fonts = []
    for size in (16, 32):
        data = (ROOT / "lamboot-core" / "src" / f"font_terminus_{size}.raw").read_bytes()
        fonts.append({"name": f"terminus-font-bold-{size}", "version": "NOASSERTION",
                      "license": "OFL-1.1", "download": "NOASSERTION", "purl": None,
                      "checksum": hashlib.sha256(data).hexdigest(),
                      "comment": f"bitmap data, lamboot-core/src/font_terminus_{size}.raw"})
    return std, fonts


def collect(tree, arch, record):
    release, commit = toolchain(record)
    check_compiler(tree, commit)
    std, fonts = extra_components(release, commit)
    tables, components, programs = {}, {}, []
    for path, rel, crate, target in binaries(tree, arch):
        table = tables.setdefault(target, package_table(target))
        linked, edges = tree_edges(crate, target, "normal,no-proc-macro")
        everything, _ = tree_edges(crate, target, "normal,build")
        root = next(k for k in linked if k[0] == crate)
        for key in everything:
            components.setdefault(key, table[key])
        extras = [std] + (fonts if crate == "lamboot-core" else [])
        for extra in extras:
            components.setdefault((extra["name"], extra["version"]), extra)
        programs.append({
            "path": rel,
            "sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
            "target": target,
            "root": root,
            "contains": sorted((linked - {root}) | {(e["name"], e["version"]) for e in extras}),
            "tools": sorted(everything - linked),
            "edges": sorted(edges),
        })
    return components, programs, release


def spdx_id(*parts):
    return "SPDXRef-" + re.sub(r"[^A-Za-z0-9.-]", "-", "-".join(parts))


def purl(c):
    if "purl" in c:
        return c["purl"]
    if c["source"] == CRATES_IO:
        return f"pkg:cargo/{c['name']}@{c['version']}"
    # Our own crates, built from this repository and not from a registry.
    return None


def download(c):
    if "download" in c:
        return c["download"]
    if c["source"] == CRATES_IO:
        return f"https://crates.io/api/v1/crates/{c['name']}/{c['version']}/download"
    return "NOASSERTION"


def spdx(components, programs, arch, version, release, created):
    packages, files, relations = [], [], []
    for key, c in sorted(components.items()):
        p = {"SPDXID": spdx_id("Package", *key), "name": c["name"],
             "versionInfo": c["version"], "downloadLocation": download(c),
             "filesAnalyzed": False, "licenseConcluded": "NOASSERTION",
             "licenseDeclared": c["license"], "copyrightText": "NOASSERTION"}
        if c.get("checksum"):
            p["checksums"] = [{"algorithm": "SHA256", "checksumValue": c["checksum"]}]
        if purl(c):
            p["externalRefs"] = [{"referenceCategory": "PACKAGE-MANAGER",
                                  "referenceType": "purl", "referenceLocator": purl(c)}]
        if c.get("comment"):
            p["comment"] = c["comment"]
        elif c["source"] is None:
            p["comment"] = "built from the LamBoot repository"
        packages.append(p)
    for prog in programs:
        fid = spdx_id("File", prog["path"])
        sha1 = prog["sha1"]
        files.append({"SPDXID": fid, "fileName": "./" + prog["path"], "fileTypes": ["BINARY"],
                      "checksums": [{"algorithm": "SHA1", "checksumValue": sha1},
                                    {"algorithm": "SHA256", "checksumValue": prog["sha256"]}],
                      "licenseConcluded": "NOASSERTION", "copyrightText": "NOASSERTION",
                      "comment": f"unsigned build for {prog['target']}; the -signed.efi "
                                 "beside it is this program with .sbat and signatures added"})
        relations.append(("SPDXRef-DOCUMENT", "DESCRIBES", fid))
        relations.append((fid, "GENERATED_FROM", spdx_id("Package", *prog["root"])))
        for key in prog["contains"]:
            relations.append((fid, "CONTAINS", spdx_id("Package", *key)))
        for key in prog["tools"]:
            relations.append((spdx_id("Package", *key), "BUILD_TOOL_OF", fid))
        for a, b in prog["edges"]:
            relations.append((spdx_id("Package", *a), "DEPENDS_ON", spdx_id("Package", *b)))
    doc = {
        "spdxVersion": "SPDX-2.3",
        "dataLicense": "CC0-1.0",
        "SPDXID": "SPDXRef-DOCUMENT",
        "name": f"lamboot-{version}-{arch}",
        "creationInfo": {"created": created,
                         "creators": ["Organization: Lamco Development LLC",
                                      "Tool: lamboot-gen-sbom"],
                         "comment": f"rustc {release}"},
        "packages": packages,
        "files": files,
        "relationships": [{"spdxElementId": a, "relationshipType": r, "relatedSpdxElement": b}
                          for a, r, b in dict.fromkeys(relations)],
    }
    digest = hashlib.sha256(json.dumps(doc, sort_keys=True).encode()).hexdigest()
    doc["documentNamespace"] = f"https://lamco.ai/spdx/lamboot-{version}-{arch}-{digest}"
    return doc


def cyclonedx(components, programs, arch, version, created):
    def ref(key):
        return f"{key[0]}@{key[1]}"

    entries = []
    tool_only = {k for p in programs for k in p["tools"]} - \
        {k for p in programs for k in (p["root"], *p["contains"])}
    for key, c in sorted(components.items()):
        e = {"type": "library", "bom-ref": ref(key), "name": c["name"], "version": c["version"],
             "scope": "excluded" if key in tool_only else "required"}
        if c["license"] != "NOASSERTION":
            e["licenses"] = [{"expression": c["license"]}]
        if c.get("checksum"):
            e["hashes"] = [{"alg": "SHA-256", "content": c["checksum"]}]
        if purl(c):
            e["purl"] = purl(c)
        entries.append(e)
    depends = {}
    for prog in programs:
        entries.append({"type": "firmware", "bom-ref": prog["path"], "name": prog["path"],
                        "version": version,
                        "hashes": [{"alg": "SHA-256", "content": prog["sha256"]}]})
        depends.setdefault(prog["path"], set()).update(
            ref(k) for k in (prog["root"], *prog["contains"]))
        for a, b in prog["edges"]:
            depends.setdefault(ref(a), set()).add(ref(b))
    return {
        "bomFormat": "CycloneDX",
        "specVersion": "1.5",
        "version": 1,
        "metadata": {"timestamp": created,
                     "component": {"type": "application", "bom-ref": f"lamboot-{arch}",
                                   "name": "lamboot", "version": version}},
        "components": entries,
        "dependencies": [{"ref": r, "dependsOn": sorted(d)} for r, d in sorted(depends.items())],
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--tree", type=Path, required=True)
    ap.add_argument("--arch", choices=("x86_64", "aarch64"), required=True)
    ap.add_argument("--spdx", type=Path, required=True)
    ap.add_argument("--cyclonedx", type=Path)
    ap.add_argument("--compiler", type=Path, default=ROOT / "dist" / "rustc-version",
                    help="`rustc -vV` of the build (default: what build.sh wrote)")
    args = ap.parse_args()

    cargo_toml = tomllib.loads((ROOT / "Cargo.toml").read_text(encoding="utf-8"))
    version = cargo_toml["workspace"]["package"]["version"]
    epoch = int(os.environ.get("SOURCE_DATE_EPOCH") or output("git", "log", "-1", "--format=%ct"))
    created = datetime.datetime.fromtimestamp(epoch, datetime.timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ")
    components, programs, release = collect(args.tree.resolve(), args.arch, args.compiler)
    for prog in programs:
        # SPDX 2.3 requires a SHA-1 for every file; the SHA-256 is the one to trust.
        data = (args.tree / prog["path"]).read_bytes()
        prog["sha1"] = hashlib.sha1(data, usedforsecurity=False).hexdigest()

    documents = [(args.spdx, spdx(components, programs, args.arch, version, release, created))]
    if args.cyclonedx:
        documents.append((args.cyclonedx,
                          cyclonedx(components, programs, args.arch, version, created)))
    for path, doc in documents:
        path.write_text(json.dumps(doc, indent=1) + "\n", encoding="utf-8")
        print(f"wrote {path.name}")


if __name__ == "__main__":
    main()

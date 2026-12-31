#!/usr/bin/env python3
"""package-revision.py: each channel's package number, and the version sites of the recipes.

  package-revision.py CHANNEL "TEXT" [--date DATE]
        raise one channel's package number for a change to its recipe; the release
        stays the same. CHANNEL: apt, rpm, obs, copr, aur-bin, aur-source,
        archinstall or debian
  package-revision.py --stamp X.Y.Z [--date DATE]
        write release X.Y.Z into release.toml, the RPM spec, the OBS _service and
        the apt changelog; a recipe that named another release starts at number 1
        (sync-versions.sh calls this)
  package-revision.py --check X.Y.Z
        exit 1 and a list when one of those doesn't name X.Y.Z

--root DIR works on another tree, such as a correction line's worktree. rpm, obs
and copr share one spec and so one Release. The debian-main changelog has its
own version form (+git, +ds) and is written when an upload is prepared, so
neither --stamp nor --check touches it.
"""
import argparse
import datetime
import email.utils
import re
import sys
import textwrap
from pathlib import Path

PACKAGER = "Lamco Development LLC <office@lamco.io>"
V = r"\d+\.\d+\.\d+"
SPEC = "packaging/rpm/lamboot.spec"
TOML = "packaging/release.toml"
SERVICE = "packaging/obs/_service"
APT = "packaging/deb/debian/changelog"
DEBIAN = "packaging/debian-main/debian/changelog"
AUR = {"aur-bin": "packaging/aur/lamboot-bin", "aur-source": "packaging/aur/lamboot",
       "archinstall": "packaging/aur/lamboot-archinstall"}
TOML_SITES = (r'(?m)^(version = ")(%s)(")' % V, r'(?m)^(tag = "v)(%s)(")' % V)
SERVICE_PARAM = re.compile(r'(<param name="(?:path|filename|file)">)([^<]*)(</param>)')
SPEC_VERSION = r"(?m)^(Version:\s+)(%s)()$" % V
SPEC_RELEASE = r"(?m)^(Release:\s+)(\d+)(%\{\?dist\})"
ENTRY = re.compile(r"\Alamboot \(([^)]*)-(\d+)\) (\S+);")


def read(root, name):
    return (root / name).read_text()


def sub(text, pattern, value, name):
    """Set group 2 of every match; a pattern that matches nothing is an error."""
    text, n = re.subn(pattern, lambda m: m.group(1) + value + m.group(3), text)
    if not n:
        sys.exit(f"{name}: nothing matches {pattern}")
    return text


def wrap(text, indent, more):
    return textwrap.fill(text, 76, initial_indent=indent, subsequent_indent=more)


def deb_entry(version, dist, text, day):
    when = email.utils.format_datetime(
        datetime.datetime.combine(day, datetime.time(12), datetime.timezone.utc))
    return (f"lamboot ({version}) {dist}; urgency=medium\n\n{wrap(text, '  * ', '    ')}\n\n"
            f" -- {PACKAGER}  {when}\n\n")


def spec_entry(text, version, number, note, day):
    stamp = day.strftime("%a %b %d %Y")
    entry = f"* {stamp} {PACKAGER} - {version}-{number}\n{wrap(note, '- ', '  ')}\n\n"
    if "%changelog\n" not in text:
        sys.exit(f"{SPEC} has no %changelog")
    return text.replace("%changelog\n", "%changelog\n" + entry, 1)


def apt_top(text, name):
    m = ENTRY.match(text)
    if not m:
        sys.exit(f"{name}: the first line isn't 'lamboot (VERSION-N) DIST;'")
    return m.group(1), int(m.group(2)), m.group(3)


def raise_number(root, channel, note, day):
    """Returns {file: new text} and the new number."""
    if channel == "apt":
        text = read(root, APT)
        upstream, n, dist = apt_top(text, APT)
        return {APT: deb_entry(f"{upstream}-{n + 1}", dist, note, day) + text}, n + 1
    if channel == "debian":
        text = read(root, DEBIAN)
        upstream, n, dist = apt_top(text, DEBIAN)
        if dist == "UNRELEASED":
            # Not uploaded yet: the change joins the pending upload.
            at = text.index("\n\n --")
            return {DEBIAN: text[:at] + "\n" + wrap(note, "  * ", "    ") + text[at:]}, n
        return {DEBIAN: deb_entry(f"{upstream}-{n + 1}", "UNRELEASED", note, day) + text}, n + 1
    if channel in ("rpm", "obs", "copr"):
        text = read(root, SPEC)
        n = int(re.search(SPEC_RELEASE, text).group(2)) + 1
        version = re.search(SPEC_VERSION, text).group(2)
        return {SPEC: spec_entry(sub(text, SPEC_RELEASE, str(n), SPEC), version, n, note, day)}, n
    name = AUR[channel] + "/PKGBUILD"
    text = read(root, name)
    n = int(re.search(r"(?m)^pkgrel=(\d+)$", text).group(1)) + 1
    comment = wrap(note, f"# pkgrel {n}: ", "#   ")
    out = {name: re.sub(r"(?m)^pkgrel=\d+$", lambda m: f"{comment}\npkgrel={n}", text)}
    srcinfo = AUR[channel] + "/.SRCINFO"
    if (root / srcinfo).exists():
        out[srcinfo] = sub(read(root, srcinfo), r"(?m)^(\tpkgrel = )(\d+)()$", str(n), srcinfo)
    return out, n


def stamp(root, version, day):
    out = {}
    text = read(root, TOML)
    for pattern in TOML_SITES:
        text = sub(text, pattern, version, TOML)
    out[TOML] = text

    out[SERVICE] = SERVICE_PARAM.sub(
        lambda m: m.group(1) + re.sub(V, version, m.group(2)) + m.group(3), read(root, SERVICE))

    text = read(root, SPEC)
    if re.search(SPEC_VERSION, text).group(2) != version:
        text = sub(sub(text, SPEC_VERSION, version, SPEC), SPEC_RELEASE, "1", SPEC)
        out[SPEC] = spec_entry(text, version, 1, f"LamBoot {version}.", day)

    text = read(root, APT)
    upstream, _, dist = apt_top(text, APT)
    if upstream != version:
        out[APT] = deb_entry(f"{version}-1", dist, f"Channel repackage of LamBoot {version}.", day) + text

    for directory in AUR.values():
        name = directory + "/PKGBUILD"
        text = read(root, name)
        # sync-versions.sh writes pkgver after this, so it still names the old release.
        if re.search(r"(?m)^pkgver=(.*)$", text).group(1) != version:
            text = re.sub(r"(?m)^# pkgrel \d+: .*\n(#   .*\n)*", "", text)
            out[name] = sub(text, r"(?m)^(pkgrel=)(\d+)()$", "1", name)
            srcinfo = directory + "/.SRCINFO"
            if (root / srcinfo).exists():
                out[srcinfo] = sub(read(root, srcinfo), r"(?m)^(\tpkgrel = )(\d+)()$", "1", srcinfo)
    return out


def drift(root, version):
    found = []
    for pattern in TOML_SITES:
        m = re.search(pattern, read(root, TOML))
        if not m or m.group(2) != version:
            found.append(f"{TOML}: {m.group(0) if m else 'no version'}")
    m = re.search(SPEC_VERSION, read(root, SPEC))
    if not m or m.group(2) != version:
        found.append(f"{SPEC}: Version is {m.group(2) if m else 'missing'}")
    named = [v for p in SERVICE_PARAM.finditer(read(root, SERVICE)) for v in re.findall(V, p.group(2))]
    if set(named) != {version}:
        found.append(f"{SERVICE}: names {', '.join(sorted(set(named))) or 'no version'}")
    upstream = apt_top(read(root, APT), APT)[0]
    if upstream != version:
        found.append(f"{APT}: the top entry is for {upstream}")
    return found


def main():
    ap = argparse.ArgumentParser(usage=__doc__)
    ap.add_argument("args", nargs="*")
    ap.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    ap.add_argument("--date", type=datetime.date.fromisoformat, default=datetime.date.today())
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--stamp", metavar="X.Y.Z")
    mode.add_argument("--check", metavar="X.Y.Z")
    opts = ap.parse_args()

    if opts.check:
        found = drift(opts.root, opts.check)
        for line in found:
            print(f"DRIFT {line} (expected {opts.check})")
        return 1 if found else 0
    if opts.stamp:
        files = stamp(opts.root, opts.stamp, opts.date)
    else:
        channels = ("apt", "rpm", "obs", "copr", "debian", *AUR)
        if len(opts.args) != 2 or opts.args[0] not in channels or not opts.args[1].strip():
            ap.error('need CHANNEL "TEXT", CHANNEL one of ' + ", ".join(channels))
        files, number = raise_number(opts.root, opts.args[0], opts.args[1].strip(), opts.date)
        print(f"{opts.args[0]}: package number {number}")
    # Every file is computed before the first is written.
    for name, text in files.items():
        if text != read(opts.root, name):
            (opts.root / name).write_text(text)
            print(f"wrote {name}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

"""Bug-report bundle generator.

Collects every artefact needed to triage a LamBoot boot issue:

* Trust log (``/loader/boot-trust.log``)
* Boot log (``/EFI/LamBoot/reports/boot.log``)
* Boot report (``/EFI/LamBoot/reports/boot.json``)
* Audit log (``/EFI/LamBoot/reports/audit.log``)
* Policy file (``/EFI/LamBoot/policy.toml``)
* EFI variables in the LamBoot GUID namespace (if ``efivar``/``efivarfs``
  are available)
* System context: ``uname -a``, ``lsblk -o+FSTYPE,UUID,PARTUUID``,
  ``blkid``, ``efibootmgr -v``, ``mokutil --sb-state``,
  ``mokutil --list-enrolled``, kernel command line, ``/etc/os-release``
* SHA-256 of every captured artefact (``manifest.sha256``)

The output is a timestamped ``.tar.gz`` that a user can attach to an
issue or email directly. It is written mode 0600 (never over an existing file
or through a symlink), staged beside the output rather than in /tmp, and
redacted by default (:mod:`redact`): ``--no-redact`` keeps the raw values.

Design choices:
* All collection commands are best-effort. If ``efibootmgr`` is not
  installed the bundle still produces something useful.
* No sudo is attempted automatically. If a file is unreadable, the
  bundle records the failure in ``collection.log`` and continues.
* The tool never modifies anything — strictly read-only.
"""
from __future__ import annotations

import dataclasses
import datetime as dt
import hashlib
import json
import os
import pathlib
import socket
import subprocess
import tarfile
import tempfile
from typing import Optional

from . import artefacts
from . import pathstate
from . import redact as redact_mod


@dataclasses.dataclass
class Collected:
    source: str
    archive_path: str
    size_bytes: int
    sha256: str


@dataclasses.dataclass
class CollectionLog:
    collected: list
    skipped: list
    started: dt.datetime
    finished: Optional[dt.datetime]
    bundle_path: Optional[pathlib.Path]
    esp_unreadable: bool = False

    def as_text(self) -> str:
        lines = [f"# lamboot-inspect dump — {self.started.isoformat()}"]
        if self.finished:
            span = (self.finished - self.started).total_seconds()
            lines.append(f"# duration: {span:.3f}s")
        lines.append("")
        lines.append("# Collected")
        for c in self.collected:
            lines.append(
                f"{c.sha256}  {c.size_bytes:>10}  {c.archive_path}  (from {c.source})"
            )
        if self.skipped:
            lines.append("")
            lines.append("# Skipped / errors")
            for entry in self.skipped:
                lines.append(entry)
        return "\n".join(lines) + "\n"


ESP_ARTEFACTS = (
    # (on-ESP relative path, bundle archive path)
    ("loader/boot-trust.log", "trust/boot-trust.log"),
    ("EFI/LamBoot/reports/trust.log", "trust/trust.log"),
    ("EFI/LamBoot/reports/boot.log", "reports/boot.log"),
    ("EFI/LamBoot/reports/boot.json", "reports/boot.json"),
    ("EFI/LamBoot/reports/audit.log", "reports/audit.log"),
    ("EFI/LamBoot/reports/error.json", "reports/error.json"),
    ("EFI/LamBoot/policy.toml", "config/policy.toml"),
    ("EFI/LamBoot/modules/manifest.toml", "config/manifest.toml"),
)


# Optional system-probe commands. Each tuple is
# (archive name, argv, allowed-to-fail).
PROBES = (
    ("system/uname.txt", ["uname", "-a"], False),
    ("system/os-release.txt", ["cat", "/etc/os-release"], True),
    ("system/cmdline.txt", ["cat", "/proc/cmdline"], True),
    ("system/lsblk.txt", ["lsblk", "-o", "NAME,SIZE,FSTYPE,UUID,PARTUUID,MOUNTPOINT"], True),
    ("system/blkid.txt", ["blkid"], True),
    ("system/efibootmgr.txt", ["efibootmgr", "-v"], True),
    ("system/mokutil-sbstate.txt", ["mokutil", "--sb-state"], True),
    ("system/mokutil-enrolled.txt", ["mokutil", "--list-enrolled"], True),
)


# EFI variable names in the LamBoot GUID namespace (4C414D42-...).
# Exported via efivarfs if present.
LAMBOOT_VARS = (
    "LamBootCrashCounter",
    "LamBootLastBootStatus",
    "LamBootFallbackEnable",
    "LamBootTelemetry",
)
LAMBOOT_GUID_SUFFIX = "4c414d42-4f4f-5400-0000-000000000001"


def find_esp_mount() -> Optional[pathlib.Path]:
    """Locate the ESP mount point, trying standard locations first."""
    found = artefacts.find_esp().root
    if found is not None:
        return found
    # Ask findmnt as a fallback.
    try:
        out = subprocess.run(
            ["findmnt", "-no", "TARGET", "-t", "vfat", "--source", "/dev/disk/by-partuuid"],
            capture_output=True,
            text=True,
            check=False,
            timeout=5,
        )
        for line in out.stdout.splitlines():
            p = pathlib.Path(line.strip())
            if pathstate.probe_dir(p) and pathstate.probe(p / "EFI"):
                return p
    except (OSError, subprocess.SubprocessError):
        pass
    return None


def write_private_file(path: pathlib.Path, data: bytes, *, replace: bool = False) -> None:
    """Write ``data`` to a file readable by its owner only.

    Never follows a symlink. An existing file is refused unless ``replace``
    asks for it to be overwritten (and then it's set to 0600 too).
    """
    flags = os.O_WRONLY | os.O_CREAT | os.O_NOFOLLOW | (os.O_TRUNC if replace else os.O_EXCL)
    fd = os.open(path, flags, 0o600)
    with os.fdopen(fd, "wb") as f:
        os.fchmod(f.fileno(), 0o600)
        f.write(data)


def _system_identity() -> "tuple[str, str]":
    try:
        machine_id = pathlib.Path("/etc/machine-id").read_text().strip()
    except OSError:
        machine_id = ""
    return socket.gethostname(), machine_id


def _sha256_path(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _stage_file(destination: pathlib.Path, data: bytes) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    destination.write_bytes(data)
    destination.chmod(0o600)


def _copy_into(
    source: pathlib.Path,
    staging_root: pathlib.Path,
    archive_rel: str,
    collected: list,
    skipped: list,
    redactor: Optional[redact_mod.Redactor],
) -> None:
    destination = staging_root / archive_rel
    try:
        data = source.read_bytes()
    except PermissionError:
        skipped.append(f"{source}: unreadable, requires root")
        return
    except OSError as e:
        skipped.append(f"{source}: {e}")
        return
    if redactor is not None:
        data = redactor.data(data, name=archive_rel)
    _stage_file(destination, data)
    collected.append(
        Collected(
            source=str(source),
            archive_path=archive_rel,
            size_bytes=len(data),
            sha256=hashlib.sha256(data).hexdigest(),
        )
    )


def _run_probe(
    argv: list,
    staging_root: pathlib.Path,
    archive_rel: str,
    collected: list,
    skipped: list,
    allow_fail: bool,
    redactor: Optional[redact_mod.Redactor],
) -> None:
    import shutil

    tool = argv[0]
    if shutil.which(tool) is None:
        skipped.append(f"probe {' '.join(argv)}: tool not installed" + ("" if allow_fail else " (required)"))
        return
    try:
        result = subprocess.run(
            argv,
            capture_output=True,
            text=True,
            check=False,
            timeout=10,
        )
    except (OSError, subprocess.SubprocessError) as e:
        skipped.append(f"probe {' '.join(argv)}: {e}")
        return
    body = (
        f"$ {' '.join(argv)}\n"
        f"# exit {result.returncode}\n\n"
        f"{result.stdout}\n"
    )
    if result.stderr:
        body += "# stderr\n" + result.stderr
    data = body.encode("utf-8", errors="replace")
    if redactor is not None:
        data = redactor.data(data, name=archive_rel)
    _stage_file(staging_root / archive_rel, data)
    collected.append(
        Collected(
            source="probe:" + " ".join(argv),
            archive_path=archive_rel,
            size_bytes=len(data),
            sha256=hashlib.sha256(data).hexdigest(),
        )
    )


def _collect_efi_vars(
    staging_root: pathlib.Path,
    collected: list,
    skipped: list,
    redactor: Optional[redact_mod.Redactor],
    efivarfs: pathlib.Path,
) -> None:
    mounted = pathstate.probe_dir(efivarfs)
    if mounted is None:
        skipped.append(f"efivars: {efivarfs} unreadable, requires root")
        return
    if not mounted:
        skipped.append(f"efivars: {efivarfs} not mounted")
        return
    any_found = False
    for var_name in LAMBOOT_VARS:
        candidate = efivarfs / f"{var_name}-{LAMBOOT_GUID_SUFFIX}"
        here = pathstate.probe(candidate)
        if here is None:
            skipped.append(f"efivar {var_name}: unreadable, requires root")
            continue
        if not here:
            continue
        try:
            data = candidate.read_bytes()
        except OSError as e:
            skipped.append(f"efivar {var_name}: {e}")
            continue
        any_found = True
        # The last-entry variable holds an entry id, which can carry the
        # machine id; replacing a string in a variable changes its length, so
        # the redacted copy is evidence of the value's presence, not a restorable image.
        if redactor is not None:
            data = redactor.data(data, name=f"efivars/{candidate.name}")
        archive_rel = f"efivars/{candidate.name}"
        _stage_file(staging_root / archive_rel, data)
        collected.append(
            Collected(
                source=str(candidate),
                archive_path=archive_rel,
                size_bytes=len(data),
                sha256=hashlib.sha256(data).hexdigest(),
            )
        )
    if not any_found:
        skipped.append("efivars: no LamBoot variables present")


def _normalize_member(info: tarfile.TarInfo) -> tarfile.TarInfo:
    info.mode = 0o700 if info.isdir() else 0o600
    return info


def run(
    output: pathlib.Path,
    esp_mount: Optional[pathlib.Path] = None,
    *,
    redact: bool = True,
    probes: Optional[tuple] = None,
    identity: Optional["tuple[str, str]"] = None,
    efivars: Optional[pathlib.Path] = None,
) -> CollectionLog:
    """Produce a diagnostic bundle and return the collection log.

    Args:
        output: Path where the .tar.gz bundle will be written (a new file, 0600).
        esp_mount: Override ESP mount detection (useful for testing).
        redact: Replace hostname, machine id, UUIDs, ``root=``/``resume=`` values
            and MOK subjects and serials with per-bundle tokens.
        probes, identity, efivars: Injection points for tests.
    """
    started = dt.datetime.now()
    collected: list = []
    skipped: list = []
    esp_unreadable = False

    if esp_mount is None:
        esp_mount = find_esp_mount()
        esp_unreadable = esp_mount is None and bool(artefacts.find_esp().unreadable)

    hostname, machine_id = identity if identity is not None else _system_identity()
    redactor = redact_mod.Redactor(hostname=hostname, machine_id=machine_id) if redact else None

    output.parent.mkdir(parents=True, exist_ok=True)
    # Staged beside the bundle: a private directory the caller chose, not /tmp.
    with tempfile.TemporaryDirectory(prefix=".lamboot-inspect-", dir=output.parent) as tmp:
        staging = pathlib.Path(tmp) / "lamboot-inspect-dump"
        staging.mkdir(mode=0o700)

        if esp_mount is not None:
            for rel, archive_rel in ESP_ARTEFACTS:
                source = esp_mount / rel
                present = pathstate.probe(source)
                if present is None:
                    skipped.append(f"{source}: unreadable, requires root")
                    continue
                if present:
                    _copy_into(source, staging, archive_rel, collected, skipped, redactor)
                else:
                    skipped.append(f"ESP artefact missing: {source}")
        elif esp_unreadable:
            skipped.append("ESP: exists but this user can't read it, requires root")
        else:
            skipped.append("ESP: could not locate mount point")

        for archive_rel, argv, allow_fail in (PROBES if probes is None else probes):
            _run_probe(argv, staging, archive_rel, collected, skipped, allow_fail, redactor)

        _collect_efi_vars(staging, collected, skipped, redactor,
                          efivars or pathlib.Path("/sys/firmware/efi/efivars"))

        log = CollectionLog(
            collected=collected,
            skipped=skipped,
            started=started,
            finished=dt.datetime.now(),
            bundle_path=output,
            esp_unreadable=esp_unreadable,
        )
        log_text = log.as_text().encode("utf-8")
        _stage_file(staging / "collection.log", redactor.data(log_text, vfat=True) if redactor else log_text)

        # Which rules ran, never the salt: the tokens can't be turned back into values.
        info = {
            "redacted": redactor is not None,
            "rules": redactor.rules() if redactor else [],
            "note": "tokens are derived from a per-bundle salt that is not stored; the same "
            "value has the same token everywhere in this bundle and a different one in any other",
        }
        _stage_file(staging / "redaction.json", (json.dumps(info, indent=2) + "\n").encode())

        # Manifest: repeat the sha256 + path list for quick scanning.
        manifest = "\n".join(f"{c.sha256}  {c.archive_path}" for c in collected)
        _stage_file(staging / "manifest.sha256", (manifest + "\n").encode())

        fd = os.open(output, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "wb") as raw, tarfile.open(fileobj=raw, mode="w:gz") as tar:
            tar.add(staging, arcname="lamboot-inspect-dump", filter=_normalize_member)

    log.finished = dt.datetime.now()
    return log

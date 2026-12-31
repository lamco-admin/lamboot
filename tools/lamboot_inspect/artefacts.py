"""Finding and reading LamBoot's ESP artefacts without hiding why one is missing.

The trust log, boot log, boot.json and audit.log live on the ESP. Four things
can be true of each, and inspect says which:

* ``ok``            - read and parsed
* ``recovered``     - parsed only by the tolerant reader (an old LamBoot's boot.json)
* ``parse_failed``  - the file exists and couldn't be parsed
* ``unreadable``    - the file (or the ESP holding it) exists and this user can't read it
* ``missing``       - nothing is there

A missing artefact is normal (a host that never booted LamBoot); the other three
are findings, because "no artefacts" must never be the answer for a file that is
there. Core writes the trust log to ``/loader/boot-trust.log`` and, on firmware
with the ConOut/FAT coupling quirk, to ``/EFI/LamBoot/reports/trust.log``; both
are searched.
"""
from __future__ import annotations

import dataclasses
import json
import os
import pathlib
from typing import Optional

from . import audit as audit_mod
from . import boot_log as bl
from . import envelope as env_mod
from . import pathstate
from . import report as report_mod
from . import trust_log as tl

CATEGORY = "inspect"

DEFAULT_ESP_MOUNTS = (
    pathlib.Path("/boot/efi"),
    pathlib.Path("/efi"),
    pathlib.Path("/boot"),
)

TRUST_LOG_RELS = ("loader/boot-trust.log", "EFI/LamBoot/reports/trust.log")

ARTEFACT_RELS = {
    "boot_log": ("EFI/LamBoot/reports/boot.log",),
    "boot_json": ("EFI/LamBoot/reports/boot.json",),
    "audit_log": ("EFI/LamBoot/reports/audit.log",),
    "policy": ("EFI/LamBoot/policy.toml",),
    "trust_log": TRUST_LOG_RELS,
}

LABELS = {
    "esp": "ESP",
    "trust_log": "trust log",
    "boot_log": "boot log",
    "boot_json": "boot.json",
    "audit_log": "audit.log",
    "policy": "policy.toml",
}

_esp_override: Optional[pathlib.Path] = None


def set_esp_override(path: Optional[str]) -> None:
    global _esp_override
    _esp_override = pathlib.Path(path) if path else None


@dataclasses.dataclass
class EspSearch:
    root: Optional[pathlib.Path] = None
    unreadable: list = dataclasses.field(default_factory=list)


def _can_see_efi(candidate: pathlib.Path) -> Optional[bool]:
    """True/False for "has an EFI directory"; None when this user can't tell.

    The ESP is usually mounted ``umask=0077``: the mount point is visible and
    nothing under it is, so asking about a child is a permission failure, not
    an answer.
    """
    here = pathstate.probe_dir(candidate)
    if not here:
        return here
    return pathstate.probe(candidate / "EFI")


def find_esp() -> EspSearch:
    if _esp_override is not None:
        # A directory named with --esp is taken as the ESP; it needn't hold EFI/.
        named = pathstate.probe_dir(_esp_override)
        if named is None:
            return EspSearch(unreadable=[_esp_override])
        if not named:
            return EspSearch()
        if os.access(_esp_override, os.R_OK | os.X_OK):
            return EspSearch(root=_esp_override)
        return EspSearch(unreadable=[_esp_override])
    found = EspSearch()
    for candidate in DEFAULT_ESP_MOUNTS:
        seen = _can_see_efi(candidate)
        if seen:
            found.root = candidate
            return found
        if seen is None:
            found.unreadable.append(candidate)
    return found


@dataclasses.dataclass
class Located:
    path: Optional[pathlib.Path]
    state: str  # "found" | "missing" | "unreadable"
    searched: list = dataclasses.field(default_factory=list)
    esp_blocked: bool = False


def _exists(path: pathlib.Path) -> Optional[bool]:
    return pathstate.probe(path)


def locate(key: str, explicit: Optional[str] = None) -> Located:
    """Where an artefact is, or why it isn't."""
    if explicit:
        path = pathlib.Path(explicit)
        here = _exists(path)
        if here:
            return Located(path, "found", [path])
        return Located(path, "unreadable" if here is None else "missing", [path])

    esp = find_esp()
    if esp.root is None:
        if esp.unreadable:
            return Located(esp.unreadable[0], "unreadable", list(esp.unreadable), esp_blocked=True)
        return Located(None, "missing")

    candidates = [esp.root / rel for rel in ARTEFACT_RELS[key]]
    present, blocked = [], False
    for c in candidates:
        here = _exists(c)
        if here:
            present.append(c)
        elif here is None:
            blocked = True
    if present:
        # Both trust-log paths can exist when firmware changed under an installed
        # LamBoot. The one written last is the one the latest boot used.
        newest = max(present, key=lambda p: (_mtime(p), -candidates.index(p)))
        return Located(newest, "found", candidates)
    return Located(candidates[0], "unreadable" if blocked else "missing", candidates)


def _mtime(path: pathlib.Path) -> float:
    try:
        return path.stat().st_mtime
    except OSError:
        return 0.0


def finding_unreadable(key: str, path: Optional[pathlib.Path], why: str = "") -> env_mod.Finding:
    label = LABELS[key]
    where = f" at {path}" if path else ""
    return env_mod.Finding(
        id="inspect.artefact_unreadable",
        category=CATEGORY,
        severity=env_mod.SEV_WARNING,
        status="skip",
        title=f"Requires root: the {label} can't be read",
        message=f"The {label}{where} exists but this user can't read it"
        + (f" ({why})" if why else "") + ". The ESP is usually mounted so that only root can read it.",
        context={"artefact": key, "path": str(path) if path else None},
        remediation=env_mod.remediation(
            "Run lamboot-inspect as root.", "sudo lamboot-inspect summary"
        ),
    )


def finding_parse_failed(
    key: str, path: pathlib.Path, message: str, line: Optional[int] = None,
    column: Optional[int] = None, severity: str = env_mod.SEV_ERROR, extra: Optional[dict] = None,
) -> env_mod.Finding:
    label = LABELS[key]
    pos = ""
    if line is not None:
        pos = f" at line {line}" + (f" column {column}" if column is not None else "")
    ctx = {"artefact": key, "file": str(path), "line": line, "column": column, "error": message}
    ctx.update(extra or {})
    return env_mod.Finding(
        id="inspect.artefact_parse_failed",
        category=CATEGORY,
        severity=severity,
        status="fail" if severity in (env_mod.SEV_ERROR, env_mod.SEV_CRITICAL) else "warn",
        title=f"The {label} couldn't be parsed",
        message=f"{path}: {message}{pos}.",
        context=ctx,
        remediation=env_mod.remediation(
            "Keep a copy of the file and attach it to a bug report.", "sudo lamboot-inspect dump"
        ),
    )


@dataclasses.dataclass
class Gathered:
    """What could be read, and findings for everything that couldn't."""

    trust: Optional[tl.ParseResult] = None
    boot: Optional[bl.ParsedBootLog] = None
    report: Optional[report_mod.BootReport] = None
    audit: Optional[audit_mod.ParsedAudit] = None
    findings: list = dataclasses.field(default_factory=list)
    state: dict = dataclasses.field(default_factory=dict)
    paths: dict = dataclasses.field(default_factory=dict)
    recovery: Optional[report_mod.ReportRecovery] = None

    def readable(self) -> bool:
        return any(v is not None for v in (self.trust, self.boot, self.report, self.audit))

    def requires_root(self) -> bool:
        """Something was there, none of it could be read, and permission is why."""
        found = {"ok", "recovered", "parse_failed"}
        return "unreadable" in self.state.values() and not found & set(self.state.values())

    def nothing_to_judge(self) -> bool:
        return not self.readable() and all(s == "missing" for s in self.state.values())


def _note(g: Gathered, key: str, state: str, path: Optional[pathlib.Path]) -> None:
    g.state[key] = state
    g.paths[key] = path


def gather(
    *,
    trust: "Optional[str]" = None,
    boot: "Optional[str]" = None,
    report: "Optional[str]" = None,
    audit: "Optional[str]" = None,
    want: "tuple" = ("trust_log", "boot_log", "boot_json", "audit_log"),
    context_only: "tuple" = (),
    last_boot_only: bool = True,
) -> Gathered:
    g = Gathered()
    explicit = {"trust_log": trust, "boot_log": boot, "boot_json": report, "audit_log": audit}
    esp_reported = False
    for key in want:
        loc = locate(key, explicit[key])
        if loc.state == "missing":
            _note(g, key, "missing", loc.path)
            continue
        if loc.state == "unreadable":
            _note(g, key, "unreadable", loc.path)
            # One locked ESP is one finding, not one per file on it.
            if not loc.esp_blocked:
                g.findings.append(finding_unreadable(key, loc.path))
            elif key in context_only:
                continue  # a side artefact nobody named, behind an ESP already reported or not needed
            elif not esp_reported:
                esp_reported = True
                g.findings.append(finding_unreadable("esp", loc.path))
            continue
        _read_one(g, key, loc.path, last_boot_only)
    return g


def _read_one(g: Gathered, key: str, path: pathlib.Path, last_boot_only: bool) -> None:
    try:
        if key == "trust_log":
            whole = tl.parse(path)
            g.trust = whole.last_boot() if last_boot_only else whole
            _note(g, key, "ok", path)
            _trust_log_findings(g, path, whole)
        elif key == "boot_log":
            g.boot = bl.parse(path)
            _note(g, key, "ok", path)
        elif key == "boot_json":
            rep, recovery = report_mod.parse_tolerant(path)
            g.report = rep
            if recovery is not None:
                g.recovery = recovery
                _note(g, key, "recovered", path)
                g.findings.append(_recovered_finding(path, recovery))
            else:
                _note(g, key, "ok", path)
            if rep.schema_version > report_mod.KNOWN_SCHEMA_VERSION:
                g.findings.append(env_mod.Finding(
                    id="inspect.report_newer_schema", category=CATEGORY,
                    severity=env_mod.SEV_INFO, status="info",
                    title="boot.json is a newer schema (newer LamBoot?)",
                    message=f"schema_version {rep.schema_version}; this lamboot-inspect reads "
                    f"up to {report_mod.KNOWN_SCHEMA_VERSION}. Known fields are shown, new ones are ignored.",
                    context={"file": str(path), "schema_version": rep.schema_version},
                ))
        elif key == "audit_log":
            g.audit = audit_mod.parse(path)
            _note(g, key, "ok", path)
    except PermissionError as e:
        _note(g, key, "unreadable", path)
        g.findings.append(finding_unreadable(key, path, e.strerror or ""))
    except json.JSONDecodeError as e:
        _note(g, key, "parse_failed", path)
        g.findings.append(finding_parse_failed(
            key, path, e.msg, getattr(e, "lineno", None), getattr(e, "colno", None),
            extra={"offset": getattr(e, "pos", None)}))
    except (OSError, ValueError) as e:
        _note(g, key, "parse_failed", path)
        g.findings.append(finding_parse_failed(key, path, str(e)))


def _recovered_finding(path: pathlib.Path, rec: report_mod.ReportRecovery) -> env_mod.Finding:
    return env_mod.Finding(
        id="inspect.report_recovered",
        category=CATEGORY,
        severity=env_mod.SEV_WARNING,
        status="warn",
        title="boot.json isn't valid JSON; read with the tolerant reader",
        message=f"{path} has {rec.reason}: strict JSON stops at line {rec.line} column {rec.column} "
        f"({rec.message}). Its values were recovered by treating every backslash as literal, "
        "which is what that writer meant.",
        context={"file": str(path), "line": rec.line, "column": rec.column, "error": rec.message,
                 "recovered": True},
        remediation=env_mod.remediation(
            "Upgrade LamBoot: 0.11.1 and later escape the path field."
        ),
    )


def _trust_log_findings(g: Gathered, path: pathlib.Path, whole: tl.ParseResult) -> None:
    if not whole.parse_errors:
        return
    bad = whole.parse_errors
    lines = [p.line_number for p in bad]
    shown = ", ".join(str(n) for n in lines[:5]) + (" ..." if len(lines) > 5 else "")
    everything = not whole.events
    g.findings.append(finding_parse_failed(
        "trust_log", path,
        f"{len(bad)} line(s) are not valid JSON records (line {shown}; {bad[0].reason}), "
        f"so {'nothing' if everything else 'those lines'} from this log is reflected in the result",
        line=lines[0],
        severity=env_mod.SEV_ERROR if everything else env_mod.SEV_WARNING,
        extra={"lines": lines, "events_parsed": len(whole.events)},
    ))

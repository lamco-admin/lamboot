"""Audit-grade inspect features: history, diff, attest.

These build on the trust-log parser + the diagnose rules engine to make the
boot record *auditable over time* (SPEC-LAMBOOT-BOOT-AUDIT-AND-HYGIENE §2):

* ``history`` — list retained past boots with a per-boot verdict.
* ``diff``    — compare two boots and flag regressions (trust downgrade, a new
                preflight issue, a changed kernel sha).
* ``attest``  — surface measured-boot state + export a boot attestation.

``history`` reads two places. The trust log itself holds every boot since it
was created, each starting at a ``boot_start`` event, so with no ``-p`` it
lists those. A directory of per-boot logs (``/loader/lamboot/history/
boot-trust.<ts>.log``, or one named with ``-p``) is read when it exists;
nothing in LamBoot writes that directory today.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys
from typing import Optional

from . import diagnose as diag
from . import envelope as env_mod
from . import pathstate
from . import registry as registry_mod
from . import trust_log as tl
from .dump import write_private_file

HISTORY_REL = "loader/lamboot/history"
# Where lamboot-trust-rotate moves older boots once the log on the ESP is long.
ARCHIVE_DIR = pathlib.Path("/var/log/lamboot")


def _esp_root(resolve_default) -> "Optional[pathlib.Path]":
    from . import artefacts

    return artefacts.find_esp().root


def _blocked(args, resolve_default, explicit: Optional[str] = None) -> "Optional[int]":
    """Exit 7 when the trust log is there and this user can't read it, else None."""
    from . import artefacts
    from .cli import _requires_root

    loc = artefacts.locate("trust_log", explicit)
    if loc.state != "unreadable" or resolve_default("trust_log", explicit) != loc.path:
        return None
    key = "esp" if loc.esp_blocked else "trust_log"
    return _requires_root(args, [artefacts.finding_unreadable(key, loc.path)])


def _requires_root_for(args, path: pathlib.Path) -> int:
    from . import artefacts
    from .cli import _requires_root

    return _requires_root(args, [artefacts.finding_unreadable("trust_log", path)])


def _verdict(result: tl.ParseResult) -> str:
    findings = diag.evaluate(diag.Ctx(result, tl.summarize(result)))
    if any(f.severity in (env_mod.SEV_ERROR, env_mod.SEV_CRITICAL) for f in findings):
        return "problems"
    if any(f.severity == env_mod.SEV_WARNING for f in findings):
        return "warnings"
    return "clean"


def _archive_dir() -> pathlib.Path:
    import os
    return pathlib.Path(os.environ.get("LAMBOOT_TRUST_ARCHIVE_DIR") or ARCHIVE_DIR)


def _history_logs(resolve_default, explicit: Optional[str]) -> "list[pathlib.Path]":
    base = pathlib.Path(explicit) if explicit else None
    if base is None:
        esp = _esp_root(resolve_default)
        base = (esp / HISTORY_REL) if esp else None
    if base is None or not pathstate.probe_dir(base):
        return []
    return sorted(base.glob("boot-trust.*.log"))


# ── history ───────────────────────────────────────────────────────────────────

def run_history(args, resolve_default, emit, io_error) -> int:
    from .cli import EXIT_OK

    if not getattr(args, "path", None):
        blocked = _blocked(args, resolve_default)
        if blocked is not None:
            return blocked
    logs = _history_logs(resolve_default, getattr(args, "path", None))
    if getattr(args, "limit", None):
        logs = logs[-args.limit:]
    rows = []
    for p in logs:
        try:
            r = tl.parse(p)
        except (OSError, ValueError):
            continue
        rows.append({"log": p.name, "events": len(r.events), "verdict": _verdict(r)})

    # No per-boot files: the boots are in the rotation archives, oldest
    # first, and then in the trust log itself. Not when a directory was named
    # with -p, which asks for that directory and nothing else.
    if not rows and not getattr(args, "path", None):
        sources = sorted(_archive_dir().glob("boot-trust.*.log")) if pathstate.probe_dir(_archive_dir()) else []
        main_log = resolve_default("trust_log", None)
        if main_log is not None and pathstate.probe(main_log):
            sources.append(main_log)
        for src in sources:
            try:
                whole = tl.parse(src)
            except (OSError, ValueError):
                continue
            for n, events in enumerate(whole.boots(), start=1):
                one = tl.ParseResult(events=events, parse_errors=[], schema_violations=[],
                                     source_path=src)
                start = events[0].note if events[0].event == tl.Event.BOOT_START.value else ""
                attempt = one.boot_attempt()
                rows.append({
                    "log": f"{src.name} boot {n}",
                    "events": len(events),
                    "verdict": _verdict(one),
                    "start": start,
                    "entry": (attempt.path or attempt.note) if attempt else "",
                })
        if getattr(args, "limit", None):
            rows = rows[-args.limit:]

    if args.json:
        return emit(args, EXIT_OK, [], {"boots": rows, "count": len(rows)})

    if not rows:
        sys.stdout.write("No retained boot history found.\n")
        return EXIT_OK
    for row in rows:
        if "entry" in row:
            sys.stdout.write(f"  {row['verdict']:9} {row['log']}  ({row['events']} events)  "
                             f"{row['entry']}  {row['start']}\n")
        else:
            sys.stdout.write(f"  {row['verdict']:9} {row['log']}  ({row['events']} events)\n")
    return EXIT_OK


# ── diff ──────────────────────────────────────────────────────────────────────

def _loaded(result: tl.ParseResult) -> "Optional[tl.TrustEvent]":
    return result.find_loaded_native() or result.find_verified_load()


def run_diff(args, resolve_default, emit, io_error) -> int:
    from .cli import EXIT_OK, EXIT_PARTIAL

    if not (getattr(args, "from_", None) and getattr(args, "to", None)):
        blocked = _blocked(args, resolve_default)
        if blocked is not None:
            return blocked
    cur = resolve_default("trust_log", None)
    history = _history_logs(resolve_default, None)

    to_path = pathlib.Path(args.to) if getattr(args, "to", None) and args.to != "current" else cur
    if getattr(args, "from_", None):
        from_path = pathlib.Path(args.from_)
    else:
        from_path = history[-1] if history else None

    for named in (from_path, to_path):
        if named is not None and pathstate.probe(pathlib.Path(named)) is None:
            return _requires_root_for(args, pathlib.Path(named))
    if from_path is None or not pathstate.probe(pathlib.Path(from_path)):
        return io_error(args, "no baseline boot to diff against (need retained history or --from)")
    if to_path is None or not pathstate.probe(to_path):
        return io_error(args, f"comparison boot not found ({to_path})")

    a = tl.parse(from_path)
    b = tl.parse(to_path)
    la, lb = _loaded(a), _loaded(b)

    findings: "list[env_mod.Finding]" = []
    # Boot-completion regression: baseline loaded a kernel natively, comparison
    # did not (the strongest diff signal — a previously-good boot now failing).
    if a.find_loaded_native() and not b.find_loaded_native():
        findings.append(env_mod.Finding(
            id="diff.boot_regressed", category="audit", severity=env_mod.SEV_ERROR, status="fail",
            title="Comparison boot did not complete a native image load",
            message="the baseline boot loaded a kernel (image_loaded_native); the comparison did not",
            remediation=env_mod.remediation(
                "The boot regressed since the baseline — inspect the comparison boot's failures.",
                "lamboot-inspect diagnose")))
    # Trust posture downgrade.
    if la and lb and la.verified_via != lb.verified_via:
        sev = env_mod.SEV_WARNING
        if la.verified_via == "shim_mok" and lb.verified_via != "shim_mok":
            sev = env_mod.SEV_ERROR
        findings.append(env_mod.Finding(
            id="diff.trust_changed", category="audit", severity=sev, status="warn",
            title="Boot trust posture changed",
            message=f"verified_via: {la.verified_via or '-'} -> {lb.verified_via or '-'}",
            context={"from": la.verified_via, "to": lb.verified_via},
            remediation=env_mod.remediation(
                "A downgrade (e.g. shim_mok -> degraded_trust_sb_off) means Secure Boot "
                "verification was lost since the baseline boot — investigate.")))
    # Kernel identity changed.
    if la and lb and la.sha256 and lb.sha256 and la.sha256 != lb.sha256:
        findings.append(env_mod.Finding(
            id="diff.kernel_changed", category="audit", severity=env_mod.SEV_INFO, status="info",
            title="Loaded kernel changed",
            message=f"sha256 {la.sha256[:16]}… -> {lb.sha256[:16]}…",
            context={"from": la.sha256, "to": lb.sha256}))
    # New preflight issues.
    na, nb = len(a.by_event("preflight_issue")), len(b.by_event("preflight_issue"))
    if nb > na:
        findings.append(env_mod.Finding(
            id="diff.new_preflight", category="audit", severity=env_mod.SEV_ERROR, status="fail",
            title="New preflight issue(s) appeared",
            message=f"preflight_issue count {na} -> {nb}", context={"from": na, "to": nb}))

    code = EXIT_PARTIAL if any(f.severity in (env_mod.SEV_ERROR, env_mod.SEV_CRITICAL) for f in findings) else EXIT_OK
    if args.json:
        return emit(args, code, findings, {"from": str(from_path), "to": str(to_path)})

    if not findings:
        sys.stdout.write(f"✓ no regressions between {pathlib.Path(from_path).name} and "
                         f"{pathlib.Path(to_path).name}\n")
        return code
    for f in findings:
        sys.stdout.write(f"  [{f.severity}] {f.id}: {f.title} — {f.message}\n")
    return code


# ── attest ────────────────────────────────────────────────────────────────────

_PCR = re.compile(r"pcr=(\d+)")


def run_attest(args, resolve_default, emit, io_error) -> int:
    from .cli import EXIT_OK

    blocked = _blocked(args, resolve_default, getattr(args, "path", None))
    if blocked is not None:
        return blocked
    path = resolve_default("trust_log", getattr(args, "path", None))
    if path is not None and pathstate.probe(path) is None:
        return _requires_root_for(args, path)
    if path is None or not pathstate.probe(path):
        return io_error(args, f"trust log not found (tried {path or 'ESP auto-detect'})")
    try:
        r = tl.parse(path).last_boot()
    except OSError as e:
        return io_error(args, f"cannot read trust log {path}: {e}")
    loaded = _loaded(r)
    bs = r.by_event("boot_start")
    measured = []
    for name in ("kernel_measured", "cmdline_measured"):
        for e in r.by_event(name):
            m = _PCR.search(e.note or "")
            measured.append({"event": name, "pcr": int(m.group(1)) if m else None})
    tpm_present = bool(measured)

    attestation = {
        "boot": (bs[0].note if bs else ""),
        "loaded_path": loaded.path if loaded else None,
        "loaded_sha256": loaded.sha256 if loaded else None,
        "verified_via": loaded.verified_via if loaded else None,
        "measured_boot": "available" if tpm_present else "unavailable (no TPM)",
        "measurements": measured,
        "source_sha256": r.source_sha256,
    }

    if getattr(args, "out", None):
        try:
            write_private_file(pathlib.Path(args.out), (json.dumps(attestation, indent=2) + "\n").encode(), replace=True)
        except OSError as e:
            return io_error(args, f"cannot write {args.out}: {e}")

    if args.json:
        return emit(args, EXIT_OK, [], {"attestation": attestation})

    sys.stdout.write("Boot attestation\n")
    for k in ("loaded_path", "loaded_sha256", "verified_via", "measured_boot"):
        sys.stdout.write(f"  {k:14} {attestation[k]}\n")
    if measured:
        sys.stdout.write(f"  measurements   {measured}\n")
    if getattr(args, "out", None):
        sys.stdout.write(f"  written        {args.out}\n")
    return EXIT_OK


# ── registry ──────────────────────────────────────────────────────────────────

for _sc in (
    registry_mod.Subcommand(
        name="history", category="Diagnostics",
        summary="List retained past boots with a per-boot trust verdict",
        syntax="lamboot-inspect history [--path DIR] [--limit N] [--json]",
        args=("--path DIR:History directory (default: ESP /loader/lamboot/history)",
              "--limit N:Show at most N past boots"),
        examples=("lamboot-inspect history", "lamboot-inspect history --limit 5 --json"),
        notes="Read-only. Each retained boot gets a clean/warnings/problems verdict via the diagnose rules.",
        see_also=("diff", "diagnose"), doc_url=registry_mod.DOC_URL,
        maturity="experimental"),
    registry_mod.Subcommand(
        name="diff", category="Diagnostics",
        summary="Compare two boots and flag regressions (trust, kernel, preflight)",
        syntax="lamboot-inspect diff [--from BOOT] [--to BOOT] [--json]",
        args=("--from BOOT:Baseline boot log (default: previous retained boot)",
              "--to BOOT:Comparison boot log (default: current boot-trust.log)"),
        examples=("lamboot-inspect diff", "lamboot-inspect diff --json"),
        notes="Flags: verified_via downgrade (e.g. shim_mok -> degraded_trust_sb_off), changed kernel sha256, new preflight issues. Read-only.",
        see_also=("history", "diagnose"), doc_url=registry_mod.DOC_URL,
        maturity="experimental"),
    registry_mod.Subcommand(
        name="attest", category="Diagnostics",
        summary="Surface measured-boot state and export a boot attestation",
        syntax="lamboot-inspect attest [--path FILE] [--out FILE] [--json]",
        args=("--out FILE:Write the attestation document (boot identity + sha + PCRs) to FILE",),
        examples=("lamboot-inspect attest", "lamboot-inspect attest --out /tmp/boot.attest.json"),
        notes="Reads kernel_measured/cmdline_measured PCR events; reports measured boot unavailable on TPM-less systems. Read-only.",
        see_also=("diagnose", "verify"), doc_url=registry_mod.DOC_URL,
        maturity="experimental"),
):
    registry_mod.register(_sc)

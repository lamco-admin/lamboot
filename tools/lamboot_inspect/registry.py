"""Data-driven subcommand registry — the Python side of the suite help contract.

The bash tools declare their subcommands via `register_subcommand` (13 fields,
0x1F-separated, in `lib/lamboot-toolkit-help.sh`); `scripts/registry-to-man`
sources the tool and renders man/website from that registry. `lamboot-inspect`
is Python, so it can't be sourced — instead it declares the *same* 13 fields
here and emits them in the identical dump format via `--dump-registry`, which
`registry-to-man` consumes for Python tools. One declaration drives argparse
help, the man page, and the website — exactly as for the bash tools.

Field order matches the bash record: name, aliases, category, summary, syntax,
args (|-joined `flag:desc`), examples (||-joined), notes, offline_capable,
requires_root, see_also (comma-joined), doc_url, maturity.
"""
from __future__ import annotations

import dataclasses
import json
import textwrap

FS = "\x1f"  # LAMBOOT_HELP_FS — the bash registry field separator.

MATURITY = ("stable", "beta", "experimental")  # SPEC-LAMBOOT-TOOLKIT-V1 section 10
DOC_URL = "https://lamco.ai/products/lamboot-tools/tools/lamboot-inspect/"

# What every subcommand can read without root on most hosts doesn't include the
# ESP: it is usually mounted so that only root can read it.
ESP_ROOT_WHEN = "the ESP is mounted so that only root can read it"


@dataclasses.dataclass(frozen=True)
class Subcommand:
    name: str
    category: str
    summary: str
    syntax: str
    args: "tuple[str, ...]" = ()
    examples: "tuple[str, ...]" = ()
    notes: str = ""
    offline_capable: bool = False
    requires_root: bool = False
    see_also: "tuple[str, ...]" = ()
    doc_url: str = DOC_URL
    maturity: str = "stable"
    aliases: "tuple[str, ...]" = ()
    requires_root_when: str = ""

    def record(self) -> str:
        """Serialize to the 13-field 0x1F record the bash registry produces."""
        return FS.join(
            (
                self.name,
                ",".join(self.aliases),
                self.category,
                self.summary,
                self.syntax,
                "|".join(a.replace("|", "/") for a in self.args),
                "||".join(self.examples),
                self.notes,
                "true" if self.offline_capable else "false",
                f"when:{self.requires_root_when}" if self.requires_root_when
                else ("true" if self.requires_root else "false"),
                ",".join(self.see_also),
                self.doc_url,
                self.maturity,
            )
        )


# Existing subcommands. New analysis subcommands (diagnose/history/diff/attest)
# are appended alongside their implementations so the two never drift.
REGISTRY: "list[Subcommand]" = [
    Subcommand(
        name="trust-log",
        category="Diagnostics",
        summary="Parse and render the LamBoot trust log",
        syntax="lamboot-inspect trust-log [--path FILE] [--format text|json|timeline|stats] [--event NAME] [--errors-only] [--no-sha] [--strict] [--json]",
        args=(
            "--path FILE:Trust log path (default: auto-detect on the ESP)",
            "--format FMT:Render mode — text (default), json, timeline, stats",
            "--event NAME:Show only events of this name",
            "--errors-only:Show only failures and warnings",
            "--no-sha:Omit sha256 digest columns",
            "--strict:Exit UNSAFE (4) if the log has schema/integrity violations",
        ),
        examples=(
            "lamboot-inspect trust-log",
            "lamboot-inspect trust-log --format timeline",
            "lamboot-inspect trust-log --errors-only --json",
        ),
        notes="Read-only. Parses /loader/boot-trust.log, or /EFI/LamBoot/reports/trust.log on firmware where LamBoot moves it. --json emits the shared toolkit envelope; --format json emits the detailed event view.",
        see_also=("summary", "diagnose", "boot-log"),
        doc_url=DOC_URL,
    ),
    Subcommand(
        name="boot-log",
        category="Diagnostics",
        summary="Parse and render the human-readable boot log",
        syntax="lamboot-inspect boot-log [--path FILE] [--level DEBUG|INFO|WARN|ERROR] [--errors-only] [--format text|json] [--json]",
        args=(
            "--path FILE:boot.log path (default: auto-detect on the ESP)",
            "--level LEVEL:Show only entries at this level",
            "--errors-only:Show only warnings and errors",
            "--format FMT:Render mode — text (default) or json",
        ),
        examples=(
            "lamboot-inspect boot-log",
            "lamboot-inspect boot-log --errors-only",
        ),
        notes="Read-only. Parses /EFI/LamBoot/reports/boot.log with optional phase timing.",
        see_also=("trust-log", "summary"),
        doc_url=DOC_URL,
    ),
    Subcommand(
        name="summary",
        category="Diagnostics",
        summary="One-screen overview of the last boot (all artefacts)",
        syntax="lamboot-inspect summary [--trust-path FILE] [--boot-path FILE] [--report-path FILE] [--audit-path FILE] [--json]",
        args=(
            "--trust-path FILE:Override the trust log path",
            "--boot-path FILE:Override the boot.log path",
            "--report-path FILE:Override the boot.json path",
            "--audit-path FILE:Override the audit.log path",
        ),
        examples=(
            "lamboot-inspect summary",
            "lamboot-inspect summary --json",
        ),
        notes="Read-only. Reads the trust log, boot log, boot.json, and audit.log when present. "
        "An artefact that exists and can't be read is reported as 'requires root' (exit 7 when nothing "
        "could be read), one that can't be parsed is an error finding (exit 2), and a boot.json "
        "from LamBoot before 0.11.1, which carried unescaped backslashes, is recovered with a warning. "
        "Exit 3 when the host has no LamBoot artefacts.",
        see_also=("diagnose", "trust-log"),
        doc_url=DOC_URL,
    ),
    Subcommand(
        name="verify",
        category="Diagnostics",
        summary="Verify LamBoot's public claims are backed by code",
        syntax="lamboot-inspect verify [--repo DIR] [--verbose] [--json]",
        args=(
            "--repo DIR:Path to a LamBoot source checkout (default: current directory)",
            "--verbose:Include the specification references",
        ),
        examples=(
            "lamboot-inspect verify --repo /path/to/lamboot",
            "lamboot-inspect verify --json",
        ),
        notes="Read-only. Checks each website claim against the code path that substantiates it.",
        requires_root=False,
        see_also=("summary",),
        doc_url=DOC_URL,
    ),
    Subcommand(
        name="dump",
        category="Diagnostics",
        summary="Produce a diagnostic bundle (tar.gz) for bug reports",
        syntax="lamboot-inspect dump [--output FILE] [--esp PATH] [--no-redact] [--print-manifest]",
        args=(
            "--output FILE:Output bundle path (default: lamboot-inspect-dump-<ts>.tar.gz)",
            "--esp PATH:ESP mount point (override auto-detection)",
            "--no-redact:Keep hostname, machine-id, UUIDs, root=/resume= values and MOK details (redacted by default)",
            "--print-manifest:Print the sha256 manifest of collected files",
        ),
        examples=(
            "sudo lamboot-inspect dump",
            "sudo lamboot-inspect dump -o /tmp/bundle.tar.gz",
        ),
        notes="Read-only with respect to system state. Collects the ESP diagnostic artefacts into one archive, "
        "written mode 0600 as a new file and redacted by default; redaction.json in the bundle lists the "
        "rules applied. Exit 2 when the ESP couldn't be read (run it with sudo).",
        see_also=("summary",),
        doc_url=DOC_URL,
    ),
    Subcommand(
        name="show",
        category="Diagnostics",
        summary="Show one trust-log event in detail",
        syntax="lamboot-inspect show EVENT_ID [--path FILE] [--boot N]",
        args=(
            "EVENT_ID:Sequence number, event name, or image path",
            "--path FILE:Override the trust log path",
            "--boot N:Which boot in the log to read, 1 for the oldest (default: the last)",
        ),
        examples=(
            "lamboot-inspect show image_loaded_native",
            "lamboot-inspect show 21",
        ),
        notes="Read-only. Prints every field of the matching event in the last boot, or in boot N with --boot.",
        see_also=("trust-log",),
        doc_url=DOC_URL,
    ),
]


_ESP_READERS = frozenset({"trust-log", "boot-log", "summary", "diagnose", "history", "diff", "attest", "show", "dump"})


def _with_privilege(sc: Subcommand) -> Subcommand:
    """The readers of the ESP say when they need root; verify reads no ESP."""
    if sc.name in _ESP_READERS and not sc.requires_root and not sc.requires_root_when:
        return dataclasses.replace(sc, requires_root_when=ESP_ROOT_WHEN)
    return sc


REGISTRY[:] = [_with_privilege(s) for s in REGISTRY]


def register(subcommand: Subcommand) -> None:
    """Append a subcommand to the registry (used by analysis modules at import)."""
    if any(s.name == subcommand.name for s in REGISTRY):
        return
    REGISTRY.append(_with_privilege(subcommand))


def find(name: str) -> "Subcommand | None":
    for s in REGISTRY:
        if s.name == name or name in s.aliases:
            return s
    return None


def validate() -> "list[str]":
    return [f"{s.name}: maturity '{s.maturity}' is not one of {', '.join(MATURITY)}"
            for s in REGISTRY if s.maturity not in MATURITY]


def dump(tool_name: str, tool_version: str, toolkit_version: str) -> str:
    """The line format scripts/registry-to-man reads (--dump-registry=records)."""
    lines = [
        f"TOOL_NAME={tool_name}",
        f"TOOL_VERSION={tool_version}",
        f"TOOLKIT_VERSION={toolkit_version}",
        "---REGISTRY-BEGIN---",
        "\n".join(s.record() for s in REGISTRY),
        "---REGISTRY-END---",
    ]
    return "\n".join(lines) + "\n"


def _split_args(args: "tuple[str, ...]") -> "list[dict]":
    out = []
    for a in args:
        name, sep, desc = a.partition(":")
        out.append({"name": name, "description": desc if sep else ""})
    return out


def dump_json(tool_name: str, tool_version: str, toolkit_version: str) -> str:
    """The registry as the JSON document every tool prints for --dump-registry
    (shape: tests/support/registry.schema.json in lamboot-tools)."""
    doc = {
        "schema_version": "v1",
        "tool": tool_name,
        "version": tool_version,
        "toolkit_version": toolkit_version,
        "subcommands": [
            {
                "name": s.name,
                "aliases": list(s.aliases),
                "category": s.category,
                "summary": s.summary,
                "syntax": s.syntax,
                "args": _split_args(s.args),
                "examples": list(s.examples),
                "notes": s.notes,
                "offline_capable": s.offline_capable,
                "requires_root": s.requires_root and not s.requires_root_when,
                **({"requires_root_when": s.requires_root_when} if s.requires_root_when else {}),
                "see_also": list(s.see_also),
                "doc_url": s.doc_url,
                "maturity": s.maturity,
            }
            for s in REGISTRY
        ],
    }
    return json.dumps(doc, separators=(",", ":"), ensure_ascii=False) + "\n"


GLOBAL_FLAGS = (
    ("--help, -h", "Show this list, or one subcommand's page with help NAME"),
    ("--version", "Print the tool's version"),
    ("--json", "Emit the shared JSON envelope"),
    ("--json-schema", "Print the JSON envelope schema"),
    ("--esp PATH", "ESP mount point (default: auto-detect /boot/efi, /efi, /boot)"),
    ("--quiet, -q", "Only warnings and errors"),
    ("--verbose, -v", "Extra informational output"),
    ("--no-color", "Disable ANSI color"),
    ("--dump-registry[=records]", "Print this registry as JSON, or as the line format"),
)


def print_listing(out, tool_name: str = "lamboot-inspect") -> None:
    out.write(f"{tool_name}: subcommand reference\n\n")
    for category in dict.fromkeys(s.category for s in REGISTRY):
        out.write(f"{category}:\n")
        for s in REGISTRY:
            if s.category != category:
                continue
            tags = (" [root]" if s.requires_root else " [root: part]" if s.requires_root_when else "")
            tags += " [offline]" if s.offline_capable else ""
            tags += f" [{s.maturity}]" if s.maturity != "stable" else ""
            out.write(f"  {s.name:<28} {s.summary}{tags}\n")
        out.write("\n")
    out.write("Global flags (every subcommand):\n")
    for flag, desc in GLOBAL_FLAGS:
        out.write(f"  {flag:<26} {desc}\n")
    out.write("\nExit codes:\n")
    out.write("  0 ok   1 error   2 partial   3 noop   4 unsafe\n")
    out.write("  5 abort   6 not_applicable   7 prerequisite_missing (requires root)\n")


def print_detail(name: str, out, err, tool_name: str = "lamboot-inspect") -> int:
    s = find(name)
    if s is None:
        err.write(f"error: unknown subcommand: {name}\ntry: {tool_name} help\n")
        return 1
    out.write(f"{tool_name} {s.name}\nCategory: {s.category}\nMaturity: {s.maturity}\n\n  {s.summary}\n\n")
    out.write(f"SYNTAX:\n  {s.syntax}\n\n")
    args = [(a.partition(":")[0], a.partition(":")[2]) for a in s.args]
    if args:
        width = max(len(n) for n, _ in args)
        out.write("ARGUMENTS:\n")
        for n, d in args:
            out.write(f"  {n:<{width}}  {d}\n")
        out.write("\n")
    if s.examples:
        out.write("EXAMPLES:\n")
        for ex in s.examples:
            out.write(f"  {ex}\n")
        out.write("\n")
    if s.notes:
        out.write("NOTES:\n")
        for line in textwrap.wrap(s.notes, 76):
            out.write(f"  {line}\n")
        out.write("\n")
    out.write("OFFLINE:\n  " + ("Yes: supports --offline DISK" if s.offline_capable else "No: reads the running host's ESP, or the one named with --esp") + "\n\n")
    if s.requires_root:
        out.write("PRIVILEGE:\n  Requires root (sudo)\n\n")
    elif s.requires_root_when:
        out.write(f"PRIVILEGE:\n  Requires root only when {s.requires_root_when}\n\n")
    else:
        out.write("PRIVILEGE:\n  Runs unprivileged\n\n")
    if s.see_also:
        out.write("SEE ALSO:\n  " + ", ".join(s.see_also) + "\n\n")
    if s.doc_url:
        out.write(f"DOCUMENTATION:\n  {s.doc_url}\n")
    return 0

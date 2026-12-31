"""Boot-report consumer.

Reads the JSON boot report written by ``lamboot-core/src/report.rs`` to
``\\EFI\\LamBoot\\reports\\boot.json``. Exposes a typed view that the
CLI ``show``/``summary`` subcommands consume.

The report schema is small and stable; we surface it as-is plus a few
derived convenience fields (e.g. an ``iommu`` boolean).
"""
from __future__ import annotations

import dataclasses
import io
import json
import os
import pathlib
import re
from typing import Optional, Union

# Highest boot.json schema_version this reader knows (core's
# BOOT_REPORT_SCHEMA_VERSION). A larger one is read anyway and reported.
KNOWN_SCHEMA_VERSION = 1


@dataclasses.dataclass
class BootReport:
    lamboot_version: str = ""
    lamboot_arch: str = ""
    timestamp: str = ""
    entry_id: str = ""
    entry_name: str = ""
    entry_type: str = ""
    path: str = ""
    system_manufacturer: str = ""
    system_product: str = ""
    fleet_id: str = ""
    vmid: str = ""
    os_name: str = ""
    hypervisor: str = ""
    iommu: str = ""
    iommu_units: int = 0
    schema_version: int = 0
    boot_timing: dict = dataclasses.field(default_factory=dict)
    raw: dict = dataclasses.field(default_factory=dict)

    @property
    def iommu_present(self) -> bool:
        return bool(self.iommu)

    @property
    def entry_is_uki(self) -> bool:
        return self.entry_type == "uki"

    @property
    def entry_is_chainload(self) -> bool:
        return self.entry_type == "chainload"

    @property
    def entry_is_legacy(self) -> bool:
        return self.entry_type == "linux_legacy"


def _read_text(source: Union[str, bytes, pathlib.Path, io.IOBase]) -> str:
    if isinstance(source, (str, os.PathLike)) and not isinstance(source, bytes):
        return pathlib.Path(source).read_text(encoding="utf-8", errors="replace")
    if isinstance(source, bytes):
        return source.decode("utf-8", errors="replace")
    if hasattr(source, "read"):
        data = source.read()
        return data.decode("utf-8", errors="replace") if isinstance(data, bytes) else data
    raise TypeError(f"unsupported source type: {type(source).__name__}")


def parse(
    source: Union[str, bytes, pathlib.Path, io.IOBase],
) -> BootReport:
    return _build(json.loads(_read_text(source)))


@dataclasses.dataclass
class ReportRecovery:
    """How a report that strict JSON refused was read anyway."""

    reason: str
    line: int
    column: int
    message: str


def parse_tolerant(
    source: Union[str, bytes, pathlib.Path, io.IOBase],
) -> "tuple[BootReport, Optional[ReportRecovery]]":
    """Read a boot report, recovering LamBoot's one known malformed form.

    LamBoot before 0.11.1 wrote ``"path"`` (and the other string fields) into
    boot.json without escaping, so a UEFI path such as ``\\boot\\vmlinuz``
    carried bare backslashes and strict JSON refused the file (core's
    ``write_boot_report``, fixed by commit c4ebbf3). Those writers never escaped
    anything, so every backslash in such a file is a literal one; doubling them
    gives the document the writer meant. Any other failure still raises.
    """
    text = _read_text(source)
    try:
        return _build(json.loads(text)), None
    except json.JSONDecodeError as strict:
        if not strict.msg.startswith("Invalid \\escape"):
            raise
        try:
            obj = json.loads(text.replace("\\", "\\\\"))
        except json.JSONDecodeError:
            raise strict
        recovery = ReportRecovery(
            reason="unescaped backslashes (written by LamBoot before 0.11.1)",
            line=strict.lineno,
            column=strict.colno,
            message=strict.msg,
        )
        return _build(obj), recovery


def _build(obj: object) -> BootReport:
    if not isinstance(obj, dict):
        raise ValueError("boot report root is not a JSON object")
    return BootReport(
        lamboot_version=str(obj.get("lamboot_version", "")),
        lamboot_arch=str(obj.get("lamboot_arch", "")),
        timestamp=str(obj.get("timestamp", "")),
        entry_id=str(obj.get("entry_id", "")),
        entry_name=str(obj.get("entry_name", "")),
        entry_type=str(obj.get("entry_type", "")),
        path=str(obj.get("path", "")),
        system_manufacturer=str(obj.get("system_manufacturer", "")),
        system_product=str(obj.get("system_product", "")),
        fleet_id=str(obj.get("fleet_id", "")),
        vmid=str(obj.get("vmid", "")),
        os_name=str(obj.get("os_name", "")),
        hypervisor=str(obj.get("hypervisor", "")),
        iommu=str(obj.get("iommu", "")),
        iommu_units=int(obj.get("iommu_units", 0) or 0),
        schema_version=_int_or_zero(obj.get("schema_version", 0)),
        boot_timing=_timing(obj),
        raw=obj,
    )


def _int_or_zero(value: object) -> int:
    try:
        return int(value)  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return 0


def _timing(obj: dict) -> dict:
    """Phase timings in ms, keyed by phase name (plus ``total``).

    Schema v1 (LamBoot 0.17.0 on) writes the ``boot_timing`` object. Earlier
    releases wrote the same object as ``boot_timing_ms``; some fixtures carry it
    as a JSON string. Anything that isn't a name-to-number map reads as empty.
    """
    value = obj.get("boot_timing", obj.get("boot_timing_ms"))
    if isinstance(value, str):
        try:
            value = json.loads(value)
        except ValueError:
            return {}
    if not isinstance(value, dict):
        return {}
    return {
        str(k): v for k, v in value.items()
        if isinstance(v, (int, float)) and not isinstance(v, bool)
    }

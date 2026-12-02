"""Tests for lamboot_inspect.report and lamboot_inspect.audit."""
from __future__ import annotations

import pathlib
import sys

HERE = pathlib.Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent))

from lamboot_inspect import audit as audit_mod  # noqa: E402
from lamboot_inspect import report as report_mod  # noqa: E402

FIXTURES = HERE.parent / "fixtures"


def test_boot_json_parses_all_fields():
    r = report_mod.parse(FIXTURES / "boot.json")
    assert r.lamboot_version == "0.8.3"
    assert r.entry_type == "linux_legacy"
    assert r.entry_is_legacy
    assert not r.entry_is_uki
    assert r.os_name == "Fedora Linux"


def test_audit_log_parses_boots():
    parsed = audit_mod.parse(FIXTURES / "audit.log")
    boots = parsed.boots()
    assert len(boots) == 3
    assert boots[-1].timestamp.year == 2026


def test_audit_log_last_entry_has_timestamp():
    parsed = audit_mod.parse(FIXTURES / "audit.log")
    last = parsed.last()
    assert last is not None
    assert last.timestamp is not None
    assert "Fedora" in last.detail


def test_boot_json_v1_reads_the_boot_timing_object():
    r = report_mod.parse(FIXTURES / "boot-v1.json")
    assert r.schema_version == 1
    assert r.boot_timing == {"health": 2, "discovery": 41, "menu": 118, "total": 161}


def test_boot_json_before_v1_reads_boot_timing_ms():
    # LamBoot 0.16.5 and earlier wrote the object as boot_timing_ms.
    r = report_mod.parse(b'{"boot_timing_ms": {"health": 3, "total": 9}}')
    assert r.schema_version == 0
    assert r.boot_timing == {"health": 3, "total": 9}
    # The original fixture carries it as a JSON string.
    assert report_mod.parse(FIXTURES / "boot.json").boot_timing == {
        "health": 10, "drivers": 842, "discovery": 421,
    }


def test_boot_json_timing_that_isnt_a_map_of_numbers_reads_empty():
    for raw in (
        b'{"boot_timing": "not json"}',
        b'{"boot_timing": [1, 2]}',
        b'{"boot_timing": 161}',
        b'{"schema_version": "x"}',
    ):
        r = report_mod.parse(raw)
        assert r.boot_timing == {}
        assert r.schema_version == 0
    r = report_mod.parse(b'{"boot_timing": {"health": 2, "x": "y", "flag": true}}')
    assert r.boot_timing == {"health": 2}

"""The trust-event list is generated from lamboot-core, and drift fails here.

``tools/lamboot_inspect/trust_events.json`` is the one vocabulary lamboot-inspect
reads. ``tools/gen-trust-events.py`` rebuilds it from the event names core can
emit; these tests regenerate it and compare, so a core change that adds, renames
or drops an event fails until the file is regenerated and reviewed.
"""
from __future__ import annotations

import importlib.util
import json
import pathlib

import pytest

HERE = pathlib.Path(__file__).resolve().parent
TOOLS = HERE.parent
REPO = TOOLS.parent
CORE_SRC = REPO / "lamboot-core" / "src"
LIST_FILE = TOOLS / "lamboot_inspect" / "trust_events.json"
GENERATOR = TOOLS / "gen-trust-events.py"

needs_core = pytest.mark.skipif(not CORE_SRC.is_dir(), reason="no lamboot-core source tree")


def _generator():
    spec = importlib.util.spec_from_file_location("gen_trust_events", GENERATOR)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _committed() -> dict:
    return json.loads(LIST_FILE.read_text(encoding="utf-8"))


@needs_core
def test_committed_list_equals_a_fresh_generation():
    fresh = _generator().build_list(CORE_SRC)
    assert _committed() == fresh, (
        "trust_events.json is stale: run tools/gen-trust-events.py and review the diff"
    )


@needs_core
def test_committed_file_is_byte_identical_to_the_generator_output():
    gen = _generator()
    assert LIST_FILE.read_text(encoding="utf-8") == gen.render(gen.build_list(CORE_SRC))


@needs_core
def test_check_mode_reports_drift(tmp_path):
    gen = _generator()
    stale = tmp_path / "trust_events.json"
    data = _committed()
    data["events"]["emitted"] = data["events"]["emitted"][:-1]
    stale.write_text(gen.render(data), encoding="utf-8")
    assert gen.main(["--check", "--out", str(stale)]) == 1
    assert gen.main(["--check", "--out", str(LIST_FILE)]) == 0


def test_no_event_of_the_audit_is_lost():
    # New events are fine; test_check_mode_reports_drift keeps the list current.
    ev = _committed()["events"]
    assert len(ev["emitted"]) >= 77
    assert len(ev["reserved_by_spec"]) == 6
    assert set(ev["aliases"]) == {"driver_loaded", "driver_rejected"}


def test_the_six_specified_but_never_emitted_names_are_reserved():
    reserved = {r["name"] for r in _committed()["events"]["reserved_by_spec"]}
    assert reserved == {
        "tpm_absent",
        "shimlock_acquired",
        "shimlock_absent",
        "shim_retain_requested",
        "kernel_bytes_read",
        "initrd_registered",
    }


def test_a_reserved_name_is_never_also_emitted():
    ev = _committed()["events"]
    emitted = set(ev["emitted"])
    assert not emitted & {r["name"] for r in ev["reserved_by_spec"]}


def test_aliases_point_at_emitted_events():
    ev = _committed()["events"]
    for old, new in ev["aliases"].items():
        assert new in ev["emitted"], f"{old} -> {new} is not an emitted event"
        assert old not in ev["emitted"]
    assert ev["aliases"]["driver_loaded"] == "legacy_driver_loaded"
    assert ev["aliases"]["driver_rejected"] == "legacy_driver_rejected"


def test_the_lvm_and_measurement_events_of_the_real_logs_are_listed():
    emitted = set(_committed()["events"]["emitted"])
    for name in (
        "lvm_probe_pass_start",
        "lvm_probe_pass_end",
        "lvm_pv_probe",
        "lvm_lv_open_failed",
        "kernel_measurement_skipped",
        "cmdline_measurement_skipped",
    ):
        assert name in emitted


def test_verified_via_lists_core_literals_the_constant_omits():
    # core's ALL_VERIFIED_VIA omits `rejected` and `security_override`
    # (T5-17) although drivers.rs writes both; the list records what is written.
    via = _committed()["verified_via"]
    assert "rejected" in via["emitted"]
    assert "security_override" in via["emitted"]
    assert "native_pe_loader" in via["emitted"]


def test_extractor_ignores_comments_and_test_modules():
    gen = _generator()
    source = (
        '// TrustEvent::new("in_a_comment")\n'
        'fn a() { rec(TrustEvent::new("real_one")); }\n'
        'fn b() { rec(TrustEvent::new(\n    "split_over_lines")); }\n'
        '/* TrustEvent::new("block_comment") */\n'
        "#[cfg(test)]\nmod tests { fn t() { TrustEvent::new(\"only_in_tests\"); } }\n"
    )
    assert gen.event_names(source) == ["real_one", "split_over_lines"]


# --- the spec's event table agrees with the list ------------------------------

SPEC = REPO / "docs" / "specs" / "SPEC-NATIVE-TRUST-CHAIN.md"
needs_spec = pytest.mark.skipif(not SPEC.is_file(), reason="the spec isn't in the published tree")


def _spec_table() -> "dict[str, str]":
    """Event name to the text of its Status column, from section 6.1."""
    rows = {}
    in_table = False
    for line in SPEC.read_text(encoding="utf-8").splitlines():
        if line.startswith("### 6.1"):
            in_table = True
            continue
        if in_table and line.startswith("###"):
            break
        if in_table and line.startswith("| `"):
            cells = [c.strip() for c in line.strip().strip("|").split("|")]
            rows[cells[0].strip("`")] = cells[3] if len(cells) > 3 else ""
    return rows


@needs_spec
def test_the_spec_table_has_a_status_for_every_event():
    rows = _spec_table()
    assert rows, "no events found in SPEC-NATIVE-TRUST-CHAIN.md section 6.1"
    for name, status in rows.items():
        assert status, f"{name} has no Status cell"


@needs_spec
def test_the_spec_status_column_matches_the_generated_list():
    ev = _committed()["events"]
    emitted, reserved, aliases = set(ev["emitted"]), {r["name"] for r in ev["reserved_by_spec"]}, ev["aliases"]
    for name, status in _spec_table().items():
        if name in emitted:
            assert status.startswith("emitted"), f"{name}: {status}"
        elif name in reserved:
            assert status.startswith("reserved by spec"), f"{name}: {status}"
        elif name in aliases:
            assert status.startswith("renamed") and f"`{aliases[name]}`" in status, f"{name}: {status}"
        else:
            raise AssertionError(f"{name} is in the spec table and in none of the lists")


@needs_spec
def test_the_spec_names_the_alias_rule_and_the_generated_list():
    text = SPEC.read_text(encoding="utf-8")
    assert "trust_events.json" in text
    assert "alias" in text.lower()

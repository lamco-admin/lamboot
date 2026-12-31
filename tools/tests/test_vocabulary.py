"""The trust-event vocabulary: the generated list, aliases, reserved names and
the judgment of each event, checked against two real trust logs.

The logs in fixtures/real/ were written by LamBoot 0.17.1 built from private
main (an Ubuntu 26.04 guest booting from a logical volume, and a Fedora 45 guest
on a thin-provisioned root). Nothing in them is scrubbed.
"""
from __future__ import annotations

import json
import pathlib
import sys

HERE = pathlib.Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent))

from lamboot_inspect import diagnose as diag  # noqa: E402
from lamboot_inspect import trust_log as tl  # noqa: E402
from lamboot_inspect import vocabulary as vocab  # noqa: E402

REAL = HERE.parent / "fixtures" / "real"
UBUNTU_LOG = REAL / "lvm-ubuntu-boot-trust.log"
FEDORA_LOG = REAL / "lvm-fedora-thin-boot-trust.log"
LIST_FILE = HERE.parent.parent / "lamboot_inspect" / "trust_events.json"


def _line(event: str, **fields) -> str:
    return json.dumps({"seq": 1, "event": event, "path": "", "size": 0, "sha256": "",
                       "verified_via": "", "status": "", **fields})


def test_every_event_in_both_real_logs_is_known():
    for log in (UBUNTU_LOG, FEDORA_LOG):
        result = tl.parse(log)
        assert result.events
        unknown = sorted({e.event for e in result.events if not vocab.is_known(e.event)})
        assert unknown == [], f"{log.name}: {unknown}"


def test_the_lvm_and_measurement_events_classify():
    names = {e.event for e in tl.parse(UBUNTU_LOG).events} | {e.event for e in tl.parse(FEDORA_LOG).events}
    for name in ("lvm_probe_pass_start", "lvm_pv_probe", "lvm_lv_open_failed",
                 "lvm_probe_pass_end", "kernel_measurement_skipped", "cmdline_measurement_skipped"):
        assert name in names
        assert vocab.status_of(name) == "emitted"


def test_the_vocabulary_is_the_generated_file():
    data = json.loads(LIST_FILE.read_text(encoding="utf-8"))
    assert vocab.EMITTED == frozenset(data["events"]["emitted"])
    assert vocab.RESERVED == frozenset(r["name"] for r in data["events"]["reserved_by_spec"])
    assert vocab.ALIASES == data["events"]["aliases"]


def test_reserved_by_spec_names_are_known_and_marked():
    for name in ("tpm_absent", "shimlock_acquired", "shimlock_absent",
                 "shim_retain_requested", "kernel_bytes_read", "initrd_registered"):
        assert vocab.is_known(name)
        assert vocab.status_of(name) == "reserved"


def test_old_driver_names_are_aliases_of_the_legacy_names():
    assert vocab.status_of("driver_loaded") == "alias"
    assert vocab.canonical("driver_loaded") == "legacy_driver_loaded"
    assert vocab.canonical("driver_rejected") == "legacy_driver_rejected"
    assert vocab.canonical("boot_start") == "boot_start"


def test_a_log_with_the_old_names_reads_like_the_new_one():
    old = tl.parse([_line("driver_loaded", path="/EFI/LamBoot/drivers/ext4_x64.efi")])
    new = tl.parse([_line("legacy_driver_loaded", path="/EFI/LamBoot/drivers/ext4_x64.efi")])
    assert len(old.by_event("legacy_driver_loaded")) == 1
    assert len(new.by_event("driver_loaded")) == 1
    assert old.events[0].event == "driver_loaded"  # the log's own spelling is kept


def test_a_rejected_driver_fails_under_either_name():
    for name in ("driver_rejected", "legacy_driver_rejected"):
        result = tl.parse([_line(name)])
        assert result.events[0].is_failure()
        findings = diag.evaluate(diag.Ctx(result, tl.summarize(result)))
        assert any(f.id == "boot.event_failed" for f in findings), name


def test_an_unknown_event_is_info_not_a_failure():
    result = tl.parse([_line("event_from_a_newer_lamboot")])
    ev = result.events[0]
    assert not vocab.is_known(ev.event)
    assert ev.is_success()
    findings = diag.evaluate(diag.Ctx(result, tl.summarize(result)))
    unknown = [f for f in findings if f.id == "trust.unknown_event"]
    assert len(unknown) == 1
    assert unknown[0].severity == "info"
    assert "unknown event (newer LamBoot?)" in unknown[0].title
    assert unknown[0].context["events"] == ["event_from_a_newer_lamboot"]


def test_unknown_events_are_one_finding_however_many_there_are():
    result = tl.parse([_line("newer_a"), _line("newer_b"), _line("newer_a")])
    findings = [f for f in diag.evaluate(diag.Ctx(result, tl.summarize(result)))
                if f.id == "trust.unknown_event"]
    assert len(findings) == 1
    assert findings[0].context["events"] == ["newer_a", "newer_b"]


def test_the_real_logs_raise_no_unknown_event_finding():
    for log in (UBUNTU_LOG, FEDORA_LOG):
        result = tl.parse(log).last_boot()
        ids = {f.id for f in diag.evaluate(diag.Ctx(result, tl.summarize(result)))}
        assert "trust.unknown_event" not in ids


def test_every_judged_event_is_in_the_generated_list():
    judged = vocab.FAILURE_EVENTS | vocab.WARNING_EVENTS
    assert judged, "no events are judged"
    for name in judged:
        assert vocab.is_known(name), f"{name} is judged but not in trust_events.json"


def test_failure_events_count_as_failures():
    for name in sorted(vocab.FAILURE_EVENTS):
        ev = tl.parse([_line(name)]).events[0]
        assert ev.is_failure(), name
        assert ev.classification() == "fail"


def test_a_missed_logical_volume_name_is_a_probe_not_a_failure():
    # Core tries candidate LV names (root, pve-root, system, ubuntu-lv, ...) and
    # logs one lvm_lv_open_failed per miss; the real Ubuntu log has three and the
    # boot succeeded from the fourth.
    result = tl.parse(UBUNTU_LOG)
    misses = result.by_event("lvm_lv_open_failed")
    assert len(misses) == 3
    assert all("reason=no_such_lv" in m.note for m in misses)
    assert all(not m.is_failure() and m.classification() == "info" for m in misses)


def test_an_lv_that_core_refuses_is_a_warning():
    result = tl.parse(FEDORA_LOG)
    refused = [e for e in result.by_event("lvm_lv_open_failed") if "reason=not_linear" in e.note]
    assert len(refused) == 1
    assert refused[0].classification() == "warn"
    assert not refused[0].is_failure()


def test_the_real_logs_diagnose_without_errors():
    for log in (UBUNTU_LOG, FEDORA_LOG):
        result = tl.parse(log).last_boot()
        findings = diag.evaluate(diag.Ctx(result, tl.summarize(result)))
        assert not [f for f in findings if f.severity in ("error", "critical")], log.name


def test_a_firmware_loaded_image_is_flagged_by_its_real_event_name():
    # core writes the event image_loaded_firmware; "firmware_loadimage" is a
    # verified_via token, so a rule keyed on it as an event name never fired.
    result = tl.parse([_line("image_loaded_firmware", verified_via="firmware_loadimage")])
    findings = diag.evaluate(diag.Ctx(result, tl.summarize(result)))
    assert any(f.id == "boot.firmware_fallback" for f in findings)


def _firmware_loaded(verified_via, status, policy):
    result = tl.parse([
        _line("image_verified", verified_via=verified_via, status=status),
        _line("legacy_loadimage_used", verified_via="firmware_loadimage", note=f"size=1 policy={policy}"),
        _line("image_loaded_firmware", verified_via="firmware_loadimage", status="SUCCESS"),
    ])
    findings = diag.evaluate(diag.Ctx(result, tl.summarize(result)))
    return any(f.id == "boot.firmware_fallback" for f in findings)


def test_the_firmware_route_is_no_finding_where_it_is_the_intended_one():
    # The owner's own keys and no shim: only the firmware can check the kernel.
    assert not _firmware_loaded("degraded_trust_sb_direct", "DEFERRED", "auto")
    # A UKI that shim 16 verifies as it loads it.
    assert not _firmware_loaded("shim_mok", "DEFERRED", "auto")
    # The owner's setting.
    assert not _firmware_loaded("degraded_trust_sb_off", "SKIPPED", "never")
    # LamBoot's own loader was to load it, and didn't.
    assert _firmware_loaded("degraded_trust_sb_off", "SKIPPED", "auto")


def test_verified_via_tokens_are_the_generated_vocabulary():
    data = json.loads(LIST_FILE.read_text(encoding="utf-8"))["verified_via"]
    assert set(tl.VERIFIED_VIA_TOKENS) == set(data["emitted"]) | set(data["reserved_by_spec"])

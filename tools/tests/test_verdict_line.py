"""The post-boot verdict: one fixed line, then the findings at warning and above.

`lamboot-inspect diagnose --quiet` is what the lamboot-inspect.service oneshot
runs. Its first line has a fixed shape a log shipper can match, so the shape is
tested against the two real trust logs LamBoot 0.17.1 wrote.
"""
from __future__ import annotations

import io
import json
import pathlib
import re
import sys
from contextlib import redirect_stdout

HERE = pathlib.Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent))

from lamboot_inspect import cli  # noqa: E402
from lamboot_inspect import diagnose as diag  # noqa: E402
from lamboot_inspect import trust_log as tl  # noqa: E402

REAL = HERE.parent / "fixtures" / "real"
UBUNTU = REAL / "lvm-ubuntu-boot-trust.log"
FEDORA = REAL / "lvm-fedora-thin-boot-trust.log"

LINE_SHAPE = re.compile(
    r"^lamboot-inspect: verdict=(ok|warn|fail) events=\d+ verified_via=\S+ "
    r"kernel_sha256=([0-9a-f]{12}|-) boot=([0-9a-f]{12}|-)$"
)


def run_quiet(*args: str, boot_id=None, tmp=None):
    if boot_id is not None:
        path = tmp / "boot_id"
        path.write_text(boot_id + "\n")
        diag.BOOT_ID_PATH = path
    out = io.StringIO()
    with redirect_stdout(out):
        code = cli.main(["diagnose", "--quiet", "--esp", "/nonexistent-esp", *args])
    return code, out.getvalue()


def test_the_line_for_the_ubuntu_lv_boot(tmp_path):
    code, out = run_quiet("-p", str(UBUNTU), "--severity", "warn",
                          boot_id="3f2c9a10-77aa-4c1e-9b5d-0123456789ab", tmp=tmp_path)
    first = out.splitlines()[0]
    assert first == (
        "lamboot-inspect: verdict=warn events=25 verified_via=degraded_trust_sb_off "
        "kernel_sha256=63bd303c089e boot=3f2c9a1077aa"
    )
    assert code == 0


def test_the_line_for_the_fedora_thin_root_boot(tmp_path):
    code, out = run_quiet("-p", str(FEDORA), "--severity", "warn",
                          boot_id="abcdef01-2345-4789-8abc-def012345678", tmp=tmp_path)
    assert out.splitlines()[0] == (
        "lamboot-inspect: verdict=warn events=29 verified_via=degraded_trust_sb_off "
        "kernel_sha256=3de692df9e8d boot=abcdef012345"
    )


def test_findings_follow_the_line_one_per_row_at_warning_and_above(tmp_path):
    code, out = run_quiet("-p", str(FEDORA), "--severity", "warn", boot_id="a" * 32, tmp=tmp_path)
    rows = out.splitlines()[1:]
    assert rows == [
        "warning: trust.sb_off: Kernel was not cryptographically verified (Secure Boot off)",
        "warning: boot.event_degraded: Degraded: lvm_lv_open_failed",
    ]


def test_quiet_drops_info_findings_even_without_a_severity_option(tmp_path):
    code, out = run_quiet("-p", str(FEDORA), boot_id="b" * 32, tmp=tmp_path)
    assert not [r for r in out.splitlines()[1:] if r.startswith("info:")]


def test_a_failed_boot_says_fail_and_exits_2(tmp_path):
    code, out = run_quiet("-p", str(HERE.parent / "fixtures" / "trust-log-failed.jsonl"),
                          boot_id="c" * 32, tmp=tmp_path)
    assert out.splitlines()[0].startswith("lamboot-inspect: verdict=fail ")
    assert code == 2


def test_a_clean_boot_is_the_line_alone(tmp_path):
    code, out = run_quiet("-p", str(HERE.parent / "fixtures" / "trust-log.jsonl"),
                          boot_id="d" * 32, tmp=tmp_path)
    assert out.splitlines()[0].startswith("lamboot-inspect: verdict=ok ")
    assert len(out.splitlines()) == 1
    assert code == 0


def test_every_line_matches_the_fixed_shape(tmp_path):
    for log in (UBUNTU, FEDORA, HERE.parent / "fixtures" / "trust-log.jsonl"):
        _, out = run_quiet("-p", str(log), boot_id="e" * 32, tmp=tmp_path)
        assert LINE_SHAPE.match(out.splitlines()[0]), out.splitlines()[0]


def test_without_a_readable_boot_id_the_field_is_a_dash(tmp_path):
    diag.BOOT_ID_PATH = tmp_path / "missing"
    out = io.StringIO()
    with redirect_stdout(out):
        cli.main(["diagnose", "--quiet", "--esp", "/nonexistent-esp", "-p", str(UBUNTU)])
    assert out.getvalue().splitlines()[0].endswith(" boot=-")


def test_json_carries_the_same_line_and_the_verdict(tmp_path):
    diag.BOOT_ID_PATH = tmp_path / "missing"
    out = io.StringIO()
    with redirect_stdout(out):
        cli.main(["diagnose", "--json", "--esp", "/nonexistent-esp", "-p", str(UBUNTU)])
    data = json.loads(out.getvalue())["data"]
    assert data["verdict"] == "warn"
    assert LINE_SHAPE.match(data["summary_line"])


def test_the_line_is_about_the_last_boot_only():
    result = tl.parse(UBUNTU.read_text().splitlines() + FEDORA.read_text().splitlines()).last_boot()
    assert " events=29 " in diag.summary_line(result, [])
    assert "kernel_sha256=3de692df9e8d" in diag.summary_line(result, [])

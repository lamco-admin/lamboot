"""Tests for the audit-grade inspect features: history, diff, attest."""
from __future__ import annotations

import json
import os
import pathlib
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve()
FIXTURES = HERE.parent / "fixtures"
SCRIPT = HERE.parent.parent / "lamboot-inspect"


def run(*args: str) -> subprocess.CompletedProcess:
    env = {**os.environ, "NO_COLOR": "1"}
    return subprocess.run([sys.executable, str(SCRIPT), *args],
                          capture_output=True, text=True, env=env, check=False)


def test_attest_reports_measured_boot_and_sha():
    r = run("attest", "-p", str(FIXTURES / "trust-log.jsonl"), "--json")
    assert r.returncode == 0
    att = json.loads(r.stdout)["data"]["attestation"]
    assert att["verified_via"] == "shim_mok"
    assert att["loaded_sha256"]
    assert att["measured_boot"] == "available"


def test_attest_writes_out_file(tmp_path):
    out = tmp_path / "boot.attest.json"
    r = run("attest", "-p", str(FIXTURES / "trust-log.jsonl"), "--out", str(out))
    assert r.returncode == 0
    assert out.exists()
    assert json.loads(out.read_text())["loaded_sha256"]


def test_diff_flags_boot_regression():
    r = run("diff", "--from", str(FIXTURES / "trust-log.jsonl"),
            "--to", str(FIXTURES / "trust-log-failed.jsonl"), "--json")
    assert r.returncode == 2
    ids = [f["id"] for f in json.loads(r.stdout)["findings"]]
    assert "diff.boot_regressed" in ids


def test_diff_recovery_is_not_a_regression():
    r = run("diff", "--from", str(FIXTURES / "trust-log-failed.jsonl"),
            "--to", str(FIXTURES / "trust-log.jsonl"))
    assert r.returncode == 0


def test_diff_identical_is_clean():
    r = run("diff", "--from", str(FIXTURES / "trust-log.jsonl"),
            "--to", str(FIXTURES / "trust-log.jsonl"))
    assert r.returncode == 0
    assert "no regressions" in r.stdout


def test_history_without_dir_is_graceful():
    r = run("history", "-p", "/tmp/lamboot-no-such-history-xyz")
    assert r.returncode == 0
    assert "No retained boot history" in r.stdout


def test_history_lists_the_boots_in_the_trust_log(tmp_path):
    esp = tmp_path / "esp"
    (esp / "loader").mkdir(parents=True)
    lines = [
        {"seq": 0, "event": "boot_start", "note": "version=0.16.5"},
        {"seq": 1, "event": "boot_attempt", "path": "Old kernel"},
        {"seq": 0, "event": "boot_start", "note": "version=0.17.0"},
        {"seq": 1, "event": "kernel_load_failed", "path": "/boot/vmlinuz-bad"},
        {"seq": 2, "event": "boot_attempt", "path": "New kernel"},
    ]
    log = esp / "loader" / "boot-trust.log"
    log.write_text("\n".join(json.dumps(x) for x in lines) + "\n")
    from lamboot_inspect import audit_ext, trust_log as tl

    class Args:
        path = None
        limit = None
        json = True

    seen = {}

    def emit(args, code, findings, data):
        seen.update(data)
        return code

    rc = audit_ext.run_history(Args(), lambda key, explicit: log, emit, None)
    assert rc == 0
    assert seen["count"] == 2
    assert [b["entry"] for b in seen["boots"]] == ["Old kernel", "New kernel"]
    assert seen["boots"][1]["verdict"] == "problems"
    assert "0.17.0" in seen["boots"][1]["start"]


def test_history_reads_the_rotation_archives_before_the_log(tmp_path, monkeypatch):
    arch = tmp_path / "archive"
    arch.mkdir()
    (arch / "boot-trust.20261101T000000Z.log").write_text(
        json.dumps({"seq": 0, "event": "boot_start", "note": "version=0.16.5"}) + "\n"
        + json.dumps({"seq": 1, "event": "boot_attempt", "path": "Archived kernel"}) + "\n")
    log = tmp_path / "boot-trust.log"
    log.write_text(
        json.dumps({"seq": 0, "event": "boot_start", "note": "version=0.17.0"}) + "\n"
        + json.dumps({"seq": 1, "event": "boot_attempt", "path": "Current kernel"}) + "\n")
    monkeypatch.setenv("LAMBOOT_TRUST_ARCHIVE_DIR", str(arch))
    from lamboot_inspect import audit_ext

    class Args:
        path = None
        limit = None
        json = True

    seen = {}

    def emit(args, code, findings, data):
        seen.update(data)
        return code

    assert audit_ext.run_history(Args(), lambda key, explicit: log, emit, None) == 0
    assert [b["entry"] for b in seen["boots"]] == ["Archived kernel", "Current kernel"]


def test_history_text_output_has_one_row_per_boot(tmp_path, capsys):
    esp = tmp_path / "esp"
    (esp / "loader").mkdir(parents=True)
    lines = [
        {"seq": 0, "event": "boot_start", "note": "version=0.17.0"},
        {"seq": 1, "event": "boot_attempt", "path": "First"},
        {"seq": 0, "event": "boot_start", "note": "version=0.17.0"},
        {"seq": 1, "event": "boot_attempt", "path": "Second"},
    ]
    log = esp / "loader" / "boot-trust.log"
    log.write_text("\n".join(json.dumps(x) for x in lines) + "\n")
    from lamboot_inspect import audit_ext

    class Args:
        path = None
        limit = None
        json = False

    rc = audit_ext.run_history(Args(), lambda key, explicit: log, None, None)
    assert rc == 0
    rows = [r for r in capsys.readouterr().out.splitlines() if r.strip()]
    assert len(rows) == 2

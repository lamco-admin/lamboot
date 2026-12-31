"""An artefact that exists but can't be read or parsed is never a pass.

The lab found two ways inspect said "pass" or "no artefacts" about files that
were there. On two guests it printed "boot report parse failed: Invalid \\escape"
for LamBoot's own boot.json and went on to report status pass; as a user it said
"no diagnostic artefacts found" when the ESP was merely mode 0700. The fixtures
are real: two trust logs LamBoot 0.17.1 wrote, and the boot.json an older LamBoot
writes (rebuilt from core's pre-0.11.1 template; strict JSON stops at the same
line and column the lab saw, 8:17 on VM 130 and 8:12 on VM 201).
"""
from __future__ import annotations

import json
import os
import pathlib
import shutil
import subprocess
import sys

import pytest

HERE = pathlib.Path(__file__).resolve()
FIXTURES = HERE.parent / "fixtures"
REAL = FIXTURES / "real"
SCRIPT = HERE.parent.parent / "lamboot-inspect"

pytestmark = pytest.mark.skipif(os.geteuid() == 0, reason="permission tests need a non-root user")


EMPTY_ESP = pathlib.Path(os.environ.get("TMPDIR", "/var/tmp")) / "lamboot-inspect-test-no-esp"


def run(*args: str) -> subprocess.CompletedProcess:
    # Without --esp the tool looks at this host's /boot/efi; a test must never
    # depend on what the machine running it has there.
    if "--esp" not in args:
        args = (args[0], "--esp", str(EMPTY_ESP), *args[1:])
    env = {**os.environ, "NO_COLOR": "1"}
    return subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True,
                          env=env, check=False)


def make_esp(root: pathlib.Path, *, trust=None, trust_where="loader/boot-trust.log",
             boot_json=None, boot_log=None, audit=None) -> pathlib.Path:
    esp = root / "esp"
    reports = esp / "EFI" / "LamBoot" / "reports"
    reports.mkdir(parents=True)
    (esp / "loader").mkdir()
    if trust is not None:
        shutil.copy(trust, esp / trust_where)
    if boot_json is not None:
        shutil.copy(boot_json, reports / "boot.json")
    if boot_log is not None:
        shutil.copy(boot_log, reports / "boot.log")
    if audit is not None:
        shutil.copy(audit, reports / "audit.log")
    return esp


def finding(env: dict, finding_id: str) -> dict:
    hits = [f for f in env["findings"] if f["id"] == finding_id]
    assert hits, f"no {finding_id} in {[f['id'] for f in env['findings']]}"
    return hits[0]


# --- LAB-07: a parse failure is a finding, never a pass -----------------------


def test_a_broken_boot_json_is_a_finding_with_file_and_position(tmp_path):
    broken = tmp_path / "boot.json"
    broken.write_text('{\n  "lamboot_version": "0.17.1",\n  "path": \n}\n')
    r = run("summary", "--json", "--trust-path", str(REAL / "lvm-ubuntu-boot-trust.log"),
            "--report-path", str(broken))
    env = json.loads(r.stdout)
    f = finding(env, "inspect.artefact_parse_failed")
    assert f["severity"] == "error"
    assert f["context"]["file"] == str(broken)
    assert (f["context"]["line"], f["context"]["column"]) == (4, 1)
    assert str(broken) in f["message"] and "line 4 column 1" in f["message"]
    assert env["summary"]["status"] == "fail"
    assert r.returncode == 2 == env["exit_code"]
    assert env["data"]["artefacts_present"]["boot_json"] is False
    assert env["data"]["artefact_state"]["boot_json"] == "parse_failed"


def test_a_broken_boot_json_in_text_mode_names_the_file_and_exits_2(tmp_path):
    broken = tmp_path / "boot.json"
    broken.write_text("{ not json")
    r = run("summary", "--report-path", str(broken))
    assert r.returncode == 2
    out = r.stdout + r.stderr
    assert str(broken) in out and "line 1 column 3" in out


@pytest.mark.parametrize("name, line, column", [
    ("boot-pre-0.11.1-kernel-path.json", 8, 17),
    ("boot-pre-0.11.1-efi-path.json", 8, 12),
])
def test_old_lamboot_boot_json_is_recovered_and_says_so(name, line, column):
    # LAB-07: the path field of a boot.json from LamBoot before 0.11.1 carries
    # bare backslashes. The data is recovered, and the recovery is a finding.
    r = run("summary", "--json", "--report-path", str(REAL / name))
    env = json.loads(r.stdout)
    f = finding(env, "inspect.report_recovered")
    assert f["severity"] == "warning"
    assert (f["context"]["line"], f["context"]["column"]) == (line, column)
    assert "tolerant reader" in f["title"]
    assert env["summary"]["status"] == "warn"
    assert r.returncode == 0
    assert env["data"]["artefacts_present"]["boot_json"] is True
    assert env["data"]["artefact_state"]["boot_json"] == "recovered"
    assert env["data"]["report"]["path"].startswith("\\")
    assert "\\x08" not in json.dumps(env["data"]["report"]["path"])


def test_recovered_boot_json_values_are_the_ones_the_writer_meant():
    r = run("summary", "--json", "--report-path", str(REAL / "boot-pre-0.11.1-kernel-path.json"))
    report = json.loads(r.stdout)["data"]["report"]
    assert report["path"] == "\\boot\\vmlinuz-6.12.0-160000.41-default"
    assert report["entry_name"] == "openSUSE Leap 16.0"
    assert report["boot_timing"]["total"] == 5470


def test_recovered_boot_json_in_text_mode_shows_the_path_and_the_recovery():
    r = run("summary", "--report-path", str(REAL / "boot-pre-0.11.1-efi-path.json"))
    assert r.returncode == 0
    assert "\\EFI\\fedora\\grubx64.efi" in r.stdout
    assert "tolerant reader" in r.stdout


def test_a_valid_boot_json_has_no_recovery_finding():
    r = run("summary", "--json", "--report-path", str(REAL / "lvm-ubuntu-boot.json"))
    env = json.loads(r.stdout)
    assert not [f for f in env["findings"] if f["id"].startswith("inspect.")]
    assert env["data"]["artefact_state"]["boot_json"] == "ok"


def test_a_newer_boot_json_schema_is_info_not_an_error(tmp_path):
    newer = tmp_path / "boot.json"
    data = json.loads((REAL / "lvm-ubuntu-boot.json").read_text())
    data["schema_version"] = 7
    newer.write_text(json.dumps(data))
    env = json.loads(run("summary", "--json", "--report-path", str(newer)).stdout)
    f = finding(env, "inspect.report_newer_schema")
    assert f["severity"] == "info"
    assert env["summary"]["status"] == "pass"


def test_a_bad_line_in_the_trust_log_is_a_finding_with_its_line_number(tmp_path):
    log = tmp_path / "boot-trust.log"
    good = (REAL / "lvm-fedora-thin-boot-trust.log").read_text().splitlines()
    log.write_text("\n".join(good[:5] + ['{"seq":99,"event":"boot_att'] + good[5:]) + "\n")
    r = run("summary", "--json", "--trust-path", str(log))
    env = json.loads(r.stdout)
    f = finding(env, "inspect.artefact_parse_failed")
    assert f["context"]["lines"] == [6]
    assert f["severity"] == "warning"
    assert env["summary"]["status"] == "warn"
    assert env["data"]["artefacts_present"]["trust_log"] is True


def test_a_trust_log_with_no_parsable_line_is_an_error(tmp_path):
    log = tmp_path / "boot-trust.log"
    log.write_text("garbage\nmore garbage\n")
    r = run("summary", "--json", "--trust-path", str(log))
    env = json.loads(r.stdout)
    assert finding(env, "inspect.artefact_parse_failed")["severity"] == "error"
    assert r.returncode == 2


def test_trust_log_command_also_reports_unparsable_lines(tmp_path):
    log = tmp_path / "boot-trust.log"
    log.write_text('{"seq":0,"event":"boot_start"}\nnot json\n')
    r = run("trust-log", "--json", "-p", str(log))
    env = json.loads(r.stdout)
    assert finding(env, "inspect.artefact_parse_failed")["context"]["lines"] == [2]


# --- LAB-08: unreadable is not "no artefacts" ---------------------------------


@pytest.fixture
def locked_esp(tmp_path):
    esp = make_esp(tmp_path, trust=REAL / "lvm-ubuntu-boot-trust.log", boot_json=REAL / "lvm-ubuntu-boot.json")
    esp.chmod(0o000)
    yield esp
    esp.chmod(0o755)


@pytest.mark.parametrize("command", ["summary", "diagnose"])
def test_an_unreadable_esp_says_requires_root(locked_esp, command):
    r = run(command, "--json", "--esp", str(locked_esp))
    env = json.loads(r.stdout)
    f = finding(env, "inspect.artefact_unreadable")
    assert "Requires root" in f["title"]
    assert not [x for x in env["findings"] if x["id"] == "inspect.artefact_missing"]
    assert "no diagnostic artefacts" not in r.stdout + r.stderr
    assert r.returncode == 7 == env["exit_code"]


@pytest.mark.parametrize("command", ["summary", "diagnose"])
def test_an_unreadable_esp_in_text_mode_says_so_on_stderr(locked_esp, command):
    r = run(command, "--esp", str(locked_esp))
    assert r.returncode == 7
    assert "requires root" in r.stderr.lower()
    assert "no diagnostic artefacts" not in r.stderr


def test_an_unreadable_trust_log_beside_a_readable_boot_json(tmp_path):
    esp = make_esp(tmp_path, trust=REAL / "lvm-ubuntu-boot-trust.log", boot_json=REAL / "lvm-ubuntu-boot.json")
    (esp / "loader").chmod(0o000)
    try:
        r = run("summary", "--json", "--esp", str(esp))
    finally:
        (esp / "loader").chmod(0o755)
    env = json.loads(r.stdout)
    assert finding(env, "inspect.artefact_unreadable")["context"]["artefact"] == "trust_log"
    assert env["data"]["artefact_state"] == {
        "trust_log": "unreadable", "boot_log": "missing", "boot_json": "ok", "audit_log": "missing"}
    assert env["data"]["artefacts_present"]["boot_json"] is True
    assert r.returncode == 0 and env["summary"]["status"] == "warn"


def test_an_unreadable_file_named_with_a_path_option(tmp_path):
    log = tmp_path / "boot-trust.log"
    shutil.copy(REAL / "lvm-ubuntu-boot-trust.log", log)
    log.chmod(0o000)
    try:
        r = run("summary", "--json", "--trust-path", str(log))
    finally:
        log.chmod(0o644)
    env = json.loads(r.stdout)
    assert finding(env, "inspect.artefact_unreadable")["context"]["path"] == str(log)
    assert r.returncode == 7


# --- exit 3 when there is nothing to judge ------------------------------------


def test_diagnose_with_no_trust_log_exits_3_and_says_nothing_with_quiet(tmp_path):
    esp = make_esp(tmp_path)
    r = run("diagnose", "--quiet", "--esp", str(esp))
    assert r.returncode == 3
    assert r.stdout == "" and r.stderr == ""


def test_diagnose_with_no_trust_log_exits_3_with_a_one_line_reason(tmp_path):
    r = run("diagnose", "--esp", str(make_esp(tmp_path)))
    assert r.returncode == 3
    assert r.stdout == ""
    assert "no LamBoot trust log" in r.stderr


def test_diagnose_json_with_no_trust_log_is_status_noop(tmp_path):
    r = run("diagnose", "--json", "--esp", str(make_esp(tmp_path)))
    env = json.loads(r.stdout)
    assert r.returncode == 3 and env["summary"]["status"] == "noop"
    assert finding(env, "inspect.no_trust_log")["severity"] == "info"


def test_diagnose_on_a_host_with_no_esp_at_all_is_also_a_noop(tmp_path):
    r = run("diagnose", "--quiet", "--esp", str(tmp_path / "does-not-exist"))
    assert r.returncode == 3


def test_summary_with_no_artefacts_exits_3_not_1(tmp_path):
    r = run("summary", "--esp", str(make_esp(tmp_path)))
    assert r.returncode == 3


def test_a_named_trust_log_that_isnt_there_is_still_an_error(tmp_path):
    r = run("diagnose", "-p", str(tmp_path / "nope.log"))
    assert r.returncode == 1


# --- T5-02: both trust-log paths ----------------------------------------------


def test_the_fallback_trust_log_path_is_read(tmp_path):
    esp = make_esp(tmp_path, trust=REAL / "lvm-ubuntu-boot-trust.log",
                   trust_where="EFI/LamBoot/reports/trust.log")
    r = run("diagnose", "--json", "--esp", str(esp))
    env = json.loads(r.stdout)
    assert r.returncode == 0
    assert env["data"]["trust_log"].endswith("EFI/LamBoot/reports/trust.log")
    assert env["data"]["event_count"] == 25


def test_with_both_paths_the_one_written_last_wins(tmp_path):
    esp = make_esp(tmp_path, trust=REAL / "lvm-ubuntu-boot-trust.log")
    other = esp / "EFI/LamBoot/reports/trust.log"
    shutil.copy(REAL / "lvm-fedora-thin-boot-trust.log", other)
    os.utime(esp / "loader/boot-trust.log", (1_000_000, 1_000_000))
    os.utime(other, (2_000_000, 2_000_000))
    env = json.loads(run("diagnose", "--json", "--esp", str(esp)).stdout)
    assert env["data"]["trust_log"].endswith("reports/trust.log")
    os.utime(other, (500_000, 500_000))
    env = json.loads(run("diagnose", "--json", "--esp", str(esp)).stdout)
    assert env["data"]["trust_log"].endswith("loader/boot-trust.log")


def test_trust_log_command_finds_the_fallback_path_too(tmp_path):
    esp = make_esp(tmp_path, trust=REAL / "lvm-fedora-thin-boot-trust.log",
                   trust_where="EFI/LamBoot/reports/trust.log")
    r = run("trust-log", "--esp", str(esp), "--no-sha")
    assert r.returncode == 0 and "lvm_lv_open_failed" in r.stdout


# --- T2-20: show defaults to the last boot ------------------------------------


def _two_boots(tmp_path) -> pathlib.Path:
    first = [{"seq": 0, "event": "boot_start", "note": "version=0.17.0 crash_counter=0"},
             {"seq": 1, "event": "policy_loaded", "path": "/EFI/LamBoot/policy.toml", "note": "first boot"}]
    second = [{"seq": 0, "event": "boot_start", "note": "version=0.17.1 crash_counter=0"},
              {"seq": 1, "event": "policy_loaded", "path": "/EFI/LamBoot/policy.toml", "note": "last boot"}]
    log = tmp_path / "boot-trust.log"
    log.write_text("\n".join(json.dumps(e) for e in first + second) + "\n")
    return log


def test_show_by_seq_reads_the_last_boot_by_default(tmp_path):
    r = run("show", "1", "-p", str(_two_boots(tmp_path)))
    assert r.returncode == 0 and "last boot" in r.stdout and "first boot" not in r.stdout


def test_show_boot_option_picks_an_earlier_boot(tmp_path):
    r = run("show", "1", "--boot", "1", "-p", str(_two_boots(tmp_path)))
    assert r.returncode == 0 and "first boot" in r.stdout


def test_show_boot_out_of_range_is_an_error(tmp_path):
    r = run("show", "1", "--boot", "9", "-p", str(_two_boots(tmp_path)))
    assert r.returncode == 1 and "only 2 boot" in r.stderr


# --- a whole real ESP ---------------------------------------------------------


def test_a_real_esp_reads_in_full_with_nothing_to_complain_about(tmp_path):
    esp = make_esp(tmp_path, trust=REAL / "lvm-ubuntu-boot-trust.log", boot_json=REAL / "lvm-ubuntu-boot.json",
                   boot_log=REAL / "lvm-ubuntu-boot.log", audit=REAL / "lvm-ubuntu-audit.log")
    r = run("summary", "--json", "--esp", str(esp))
    env = json.loads(r.stdout)
    assert env["data"]["artefact_state"] == {
        "trust_log": "ok", "boot_log": "ok", "boot_json": "ok", "audit_log": "ok"}
    assert not [f for f in env["findings"] if f["id"].startswith("inspect.")]
    assert r.returncode == 0
    # The one warning is the real one: this guest booted with Secure Boot off.
    assert [f["id"] for f in env["findings"] if f["severity"] == "warning"] == ["trust.sb_off"]


# --- the other commands on a locked ESP, and --esp on a bare directory --------


@pytest.mark.parametrize("command", [["history"], ["attest"], ["trust-log"], ["boot-log"], ["show", "boot_start"]])
def test_every_reader_says_requires_root_on_a_locked_esp(locked_esp, command):
    r = run(*command, "--esp", str(locked_esp))
    assert r.returncode == 7, r.stdout + r.stderr
    assert "requires root" in r.stderr.lower()


def test_esp_option_takes_a_directory_without_an_efi_folder(tmp_path):
    esp = tmp_path / "bare"
    (esp / "loader").mkdir(parents=True)
    shutil.copy(REAL / "lvm-fedora-thin-boot-trust.log", esp / "loader" / "boot-trust.log")
    r = run("diagnose", "--json", "--esp", str(esp))
    assert r.returncode == 0 and json.loads(r.stdout)["data"]["event_count"] == 29


def test_attest_out_is_private_and_refuses_a_symlink(tmp_path):
    out = tmp_path / "boot.attest.json"
    r = run("attest", "-p", str(FIXTURES / "trust-log.jsonl"), "--out", str(out))
    assert r.returncode == 0
    assert (out.stat().st_mode & 0o777) == 0o600
    victim = tmp_path / "victim"
    victim.write_text("keep me")
    link = tmp_path / "link.json"
    link.symlink_to(victim)
    r = run("attest", "-p", str(FIXTURES / "trust-log.jsonl"), "--out", str(link))
    assert r.returncode != 0 and victim.read_text() == "keep me"


def test_attest_describes_the_last_boot_not_the_first(tmp_path):
    log = _two_boots(tmp_path)
    r = run("attest", "-p", str(log), "--json")
    note = json.loads(r.stdout)["data"]["attestation"]["boot"]
    assert "0.17.1" in note and "0.17.0" not in note

"""`lamboot-inspect dump`: a private bundle, redacted unless asked otherwise.

The bundle exists to be attached to a bug report, and the audit found it
world-readable, staged under /tmp, and carrying the hostname, filesystem UUIDs,
the kernel command line and the enrolled MOK certificates. Every sentinel value
below is made up; the test asks that none of them survives redaction and that
event names, reasons and binary hashes do.
"""
from __future__ import annotations

import json
import os
import pathlib
import shutil
import stat
import sys
import tarfile
import tempfile

import pytest

HERE = pathlib.Path(__file__).resolve()
sys.path.insert(0, str(HERE.parent.parent))

from lamboot_inspect import dump as dump_mod  # noqa: E402
from lamboot_inspect import redact  # noqa: E402

REAL = HERE.parent / "fixtures" / "real"

HOSTNAME = "sentinel-host"
MACHINE_ID = "0123456789abcdef0123456789abcdef"
FS_UUID = "deadbeef-1234-4abc-9def-0123456789ab"
PART_UUID = "cafef00d-5678-4abc-8def-ba9876543210"
VFAT_ID = "A1B2-C3D4"
MOK_SUBJECT = "CN=Sentinel Corp Signing Key, O=Sentinel Corp"
MOK_SERIAL = "5a:5a:5a:5a:5a:5a:5a:5a"
KERNEL_SHA = "63bd303c089e039b6719fc9f675a633cd3e1cace2a1a405907291f626046012d"

SENTINELS = (HOSTNAME, MACHINE_ID, FS_UUID, PART_UUID, VFAT_ID, MOK_SUBJECT, MOK_SERIAL)


def _printf(text: str) -> list:
    return ["printf", "%s", text]


PROBES = (
    ("system/uname.txt", _printf(f"Linux {HOSTNAME} 6.12.0 #1 SMP x86_64 GNU/Linux\n"), False),
    ("system/cmdline.txt", _printf(f"BOOT_IMAGE=/vmlinuz root=UUID={FS_UUID} ro resume=/dev/disk/by-uuid/{PART_UUID} quiet\n"), True),
    ("system/lsblk.txt", _printf(f"sda1 vfat {VFAT_ID} {PART_UUID}\nsda2 ext4 {FS_UUID}\n"), True),
    ("system/mokutil-enrolled.txt", _printf(
        "[key 1]\nSHA1 Fingerprint: 11:22:33\nCertificate:\n    Data:\n"
        f"        Serial Number:\n            {MOK_SERIAL}\n"
        f"        Issuer: {MOK_SUBJECT}\n        Subject: {MOK_SUBJECT}\n"), True),
)


@pytest.fixture
def esp(tmp_path):
    root = tmp_path / "esp"
    reports = root / "EFI" / "LamBoot" / "reports"
    reports.mkdir(parents=True)
    (root / "loader").mkdir()
    log = (REAL / "lvm-ubuntu-boot-trust.log").read_text()
    log = log.replace("c885d78e-fa69-446e-8794-3f8e4f1d7457", FS_UUID)
    log = log.replace("bls-ubuntu-7.0.0-56-generic", f"bls-{MACHINE_ID}-7.0.0-56-generic")
    (root / "loader" / "boot-trust.log").write_text(log)
    shutil.copy(REAL / "lvm-ubuntu-boot.log", reports / "boot.log")
    shutil.copy(REAL / "lvm-ubuntu-boot.json", reports / "boot.json")
    return root


def make_bundle(tmp_path, esp, **kw) -> pathlib.Path:
    out = tmp_path / "out" / "bundle.tar.gz"
    efivars = tmp_path / "no-efivars"
    dump_mod.run(out, esp, probes=PROBES, identity=(HOSTNAME, MACHINE_ID), efivars=efivars, **kw)
    return out


def read_bundle(path: pathlib.Path) -> dict:
    files = {}
    with tarfile.open(path) as tar:
        for member in tar.getmembers():
            if member.isfile():
                files[member.name.split("/", 1)[1]] = tar.extractfile(member).read().decode("utf-8", "replace")
    return files


def test_the_bundle_is_mode_0600(tmp_path, esp):
    out = make_bundle(tmp_path, esp)
    assert stat.S_IMODE(out.stat().st_mode) == 0o600


def test_the_bundle_is_0600_whatever_the_umask(tmp_path, esp):
    old = os.umask(0o000)
    try:
        out = make_bundle(tmp_path, esp)
    finally:
        os.umask(old)
    assert stat.S_IMODE(out.stat().st_mode) == 0o600


def test_members_are_not_world_readable(tmp_path, esp):
    out = make_bundle(tmp_path, esp)
    with tarfile.open(out) as tar:
        for member in tar.getmembers():
            assert member.mode & 0o077 == 0, member.name


def test_an_existing_bundle_is_not_overwritten(tmp_path, esp):
    out = make_bundle(tmp_path, esp)
    with pytest.raises(FileExistsError):
        dump_mod.run(out, esp, probes=PROBES, identity=(HOSTNAME, MACHINE_ID), efivars=tmp_path / "x")


def test_a_symlink_at_the_output_path_is_not_followed(tmp_path, esp):
    victim = tmp_path / "victim"
    victim.write_text("keep me")
    out = tmp_path / "out" / "bundle.tar.gz"
    out.parent.mkdir()
    out.symlink_to(victim)
    with pytest.raises(OSError):
        dump_mod.run(out, esp, probes=PROBES, identity=(HOSTNAME, MACHINE_ID), efivars=tmp_path / "x")
    assert victim.read_text() == "keep me"


def test_staging_is_beside_the_output_not_in_tmp(tmp_path, esp, monkeypatch):
    seen = []
    real = tempfile.TemporaryDirectory

    def spy(*args, **kwargs):
        seen.append(kwargs.get("dir"))
        return real(*args, **kwargs)

    monkeypatch.setattr(dump_mod.tempfile, "TemporaryDirectory", spy)
    out = make_bundle(tmp_path, esp)
    assert seen == [out.parent]


def test_redaction_is_the_default_and_removes_every_sentinel(tmp_path, esp):
    files = read_bundle(make_bundle(tmp_path, esp))
    for name, text in files.items():
        for sentinel in SENTINELS:
            assert sentinel not in text, f"{sentinel} survives in {name}"


def test_redaction_keeps_event_names_reasons_and_binary_hashes(tmp_path, esp):
    files = read_bundle(make_bundle(tmp_path, esp))
    trust = files["trust/boot-trust.log"]
    assert "image_verified" in trust and "lvm_lv_open_failed" in trust
    assert "reason=no_such_lv" in trust
    assert KERNEL_SHA in trust
    assert "degraded_trust_sb_off" in trust


def test_the_same_value_gets_the_same_token_across_files(tmp_path, esp):
    files = read_bundle(make_bundle(tmp_path, esp))
    token = None
    for line in files["system/lsblk.txt"].splitlines():
        if line.startswith("sda2"):
            token = line.split()[-1]
    assert token and token.startswith("<uuid-")
    assert token in files["trust/boot-trust.log"]


def test_tokens_differ_between_bundles(tmp_path, esp):
    a = read_bundle(make_bundle(tmp_path, esp))["system/lsblk.txt"]
    (tmp_path / "out" / "bundle.tar.gz").unlink()
    b = read_bundle(make_bundle(tmp_path, esp))["system/lsblk.txt"]
    assert a != b, "a per-bundle salt keeps tokens from being compared across bundles"


def test_root_and_resume_values_are_redacted_but_the_keys_stay(tmp_path, esp):
    cmdline = read_bundle(make_bundle(tmp_path, esp))["system/cmdline.txt"]
    assert "root=" in cmdline and "resume=" in cmdline and "quiet" in cmdline
    assert FS_UUID not in cmdline and PART_UUID not in cmdline


def test_mok_subject_and_serial_are_redacted_but_the_fingerprint_stays(tmp_path, esp):
    mok = read_bundle(make_bundle(tmp_path, esp))["system/mokutil-enrolled.txt"]
    assert "Subject:" in mok and "Issuer:" in mok and "Serial Number:" in mok
    assert MOK_SUBJECT not in mok and MOK_SERIAL not in mok
    assert "11:22:33" in mok


def test_the_manifest_lists_the_rules_applied(tmp_path, esp):
    files = read_bundle(make_bundle(tmp_path, esp))
    info = json.loads(files["redaction.json"])
    assert info["redacted"] is True
    rules = {r["rule"]: r["replacements"] for r in info["rules"]}
    for rule in ("hostname", "machine-id", "uuid", "cmdline-value", "mok-subject", "mok-serial"):
        assert rules.get(rule, 0) > 0, rule
    assert "salt" not in info


def test_the_manifest_hashes_what_the_bundle_holds(tmp_path, esp):
    import hashlib

    files = read_bundle(make_bundle(tmp_path, esp))
    for line in files["manifest.sha256"].splitlines():
        digest, name = line.split("  ", 1)
        assert hashlib.sha256(files[name].encode()).hexdigest() == digest, name


def test_no_redact_keeps_everything_and_says_so(tmp_path, esp):
    files = read_bundle(make_bundle(tmp_path, esp, redact=False))
    assert HOSTNAME in files["system/uname.txt"]
    assert FS_UUID in files["trust/boot-trust.log"]
    assert MOK_SUBJECT in files["system/mokutil-enrolled.txt"]
    assert json.loads(files["redaction.json"])["redacted"] is False


def test_the_fallback_trust_log_is_collected_too(tmp_path, esp):
    shutil.copy(esp / "loader" / "boot-trust.log", esp / "EFI" / "LamBoot" / "reports" / "trust.log")
    files = read_bundle(make_bundle(tmp_path, esp))
    assert "trust/trust.log" in files


# --- the redactor on its own ---------------------------------------------------


def test_redactor_leaves_sha256_digests_alone():
    r = redact.Redactor(hostname="h", machine_id="0" * 32, salt=b"s")
    text = f"sha256={KERNEL_SHA} seq=3"
    assert r.text(text) == text


def test_redactor_replaces_an_fqdn_hostname_and_its_short_form():
    r = redact.Redactor(hostname="web01.example.org", machine_id="0" * 32, salt=b"s")
    out = r.text("Linux web01.example.org 6.1; ssh web01 ok")
    assert "web01" not in out and "example.org" not in out


def test_redactor_ignores_an_empty_hostname():
    r = redact.Redactor(hostname="", machine_id="", salt=b"s")
    assert r.text("nothing here") == "nothing here"


def test_the_cli_dump_default_redacts(tmp_path, esp):
    import subprocess

    out = tmp_path / "cli-bundle.tar.gz"
    # An empty PATH keeps the system probes (lsblk, blkid, mokutil ...) from running here.
    env = {**os.environ, "NO_COLOR": "1", "PATH": str(tmp_path / "empty-path")}
    r = subprocess.run(
        [sys.executable, str(HERE.parent.parent / "lamboot-inspect"), "dump", "--esp", str(esp), "-o", str(out)],
        capture_output=True, text=True, env=env, check=False)
    assert r.returncode == 0, r.stderr
    assert stat.S_IMODE(out.stat().st_mode) == 0o600
    assert json.loads(read_bundle(out)["redaction.json"])["redacted"] is True
    assert FS_UUID not in read_bundle(out)["trust/boot-trust.log"]

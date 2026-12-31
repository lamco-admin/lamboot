"""A path this user may not look at is "requires root", never "nothing there" (LABR-01).

Python 3.14 made Path.exists() and Path.is_dir() answer False for every OSError,
PermissionError included, where older versions raised it for some paths. On a
guest running 3.14, `lamboot-inspect` run as a normal user then took an ESP
mounted umask=0077 for a host with no ESP and exited 3 ("No LamBoot artefacts to
judge") instead of 7. These tests make the running Python behave like 3.14 and
make the kernel answer EACCES, so they mean the same on 3.9 through 3.14 and
don't need a locked mount.
"""
from __future__ import annotations

import json
import os
import pathlib
import sys

import pytest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))

from lamboot_inspect import artefacts, cli  # noqa: E402

FIXTURES = pathlib.Path(__file__).resolve().parent / "fixtures" / "real"


@pytest.fixture
def py314_semantics(monkeypatch):
    """Path.exists/is_dir/is_file swallow every OSError, as on Python 3.14."""
    monkeypatch.setattr(pathlib.Path, "exists", lambda self, **kw: os.path.exists(self))
    monkeypatch.setattr(pathlib.Path, "is_dir", lambda self, **kw: os.path.isdir(self))
    monkeypatch.setattr(pathlib.Path, "is_file", lambda self, **kw: os.path.isfile(self))


@pytest.fixture
def locked_mount(tmp_path, monkeypatch, py314_semantics):
    """A mount point this user can see and nothing below it, like umask=0077 vfat."""
    mnt = tmp_path / "efi"
    (mnt / "EFI" / "LamBoot" / "reports").mkdir(parents=True)
    (mnt / "loader").mkdir()
    real_stat = os.stat

    def stat(path, *a, **kw):
        p = os.fspath(path)
        if p.startswith(str(mnt) + os.sep):
            raise PermissionError(13, "Permission denied", p)
        return real_stat(path, *a, **kw)

    monkeypatch.setattr(os, "stat", stat)
    monkeypatch.setattr(artefacts, "DEFAULT_ESP_MOUNTS", (mnt,))
    artefacts.set_esp_override(None)
    return mnt


def test_an_esp_this_user_cant_look_into_is_reported_unreadable_not_absent(locked_mount):
    found = artefacts.find_esp()
    assert found.root is None
    assert found.unreadable == [locked_mount]


def test_an_artefact_behind_it_is_unreadable_and_the_esp_is_the_blocker(locked_mount):
    loc = artefacts.locate("trust_log")
    assert loc.state == "unreadable"
    assert loc.esp_blocked


def test_gather_says_requires_root_and_not_nothing_to_judge(locked_mount):
    g = artefacts.gather()
    assert g.requires_root()
    assert not g.nothing_to_judge()
    assert [f.id for f in g.findings] == ["inspect.artefact_unreadable"]


def test_a_path_that_isnt_there_is_still_absent(tmp_path, py314_semantics):
    assert artefacts._exists(tmp_path / "nope") is False
    assert artefacts._exists(tmp_path) is True


def test_a_path_the_kernel_refuses_is_neither_present_nor_absent(tmp_path, monkeypatch, py314_semantics):
    def stat(path, *a, **kw):
        raise PermissionError(13, "Permission denied", os.fspath(path))

    monkeypatch.setattr(os, "stat", stat)
    assert artefacts._exists(tmp_path / "x") is None


@pytest.mark.parametrize("command", ["summary", "diagnose", "trust-log", "boot-log"])
def test_every_reader_exits_7_on_a_locked_default_esp(locked_mount, capsys, command):
    rc = cli.main([command, "--json"])
    env = json.loads(capsys.readouterr().out)
    assert rc == 7 == env["exit_code"]
    assert [f["id"] for f in env["findings"]] == ["inspect.artefact_unreadable"]
    assert "Requires root" in env["findings"][0]["title"]


@pytest.mark.parametrize("command", ["summary", "diagnose"])
def test_the_text_form_says_requires_root_on_stderr(locked_mount, capsys, command):
    rc = cli.main([command])
    err = capsys.readouterr().err
    assert rc == 7
    assert "requires root" in err.lower()
    assert "nothing to judge" not in err


@pytest.mark.parametrize("command", ["history", "diff", "attest"])
def test_the_analysis_commands_say_requires_root_too(locked_mount, capsys, command):
    rc = cli.main([command, "--json"])
    assert rc == 7
    assert "nothing to judge" not in capsys.readouterr().out


def test_dump_on_a_locked_default_esp_says_requires_root_in_its_log(locked_mount, tmp_path):
    from lamboot_inspect import dump

    log = dump.run(tmp_path / "bundle.tar.gz", probes=(), identity=("h", "m"),
                   efivars=tmp_path / "no-efivars")
    assert log.esp_unreadable
    assert any("requires root" in line for line in log.skipped)


def test_dump_of_a_named_esp_with_one_unreadable_file_says_so_per_file(tmp_path, monkeypatch, py314_semantics):
    from lamboot_inspect import dump

    esp = tmp_path / "esp"
    (esp / "loader").mkdir(parents=True)
    real_stat = os.stat

    def stat(path, *a, **kw):
        if os.fspath(path).endswith("boot-trust.log"):
            raise PermissionError(13, "Permission denied", os.fspath(path))
        return real_stat(path, *a, **kw)

    monkeypatch.setattr(os, "stat", stat)
    log = dump.run(tmp_path / "b.tar.gz", esp, probes=(), identity=("h", "m"), efivars=tmp_path / "none")
    assert any("boot-trust.log" in line and "requires root" in line for line in log.skipped)
    assert not any("boot-trust.log" in line and "missing" in line for line in log.skipped)


def test_probe_tells_absent_from_forbidden_from_present(tmp_path, monkeypatch, py314_semantics):
    from lamboot_inspect import pathstate

    (tmp_path / "d").mkdir()
    (tmp_path / "f").write_text("x")
    assert pathstate.probe(tmp_path / "f") is True
    assert pathstate.probe(tmp_path / "gone") is False
    assert pathstate.probe(tmp_path / "f" / "below-a-file") is False
    assert pathstate.probe_dir(tmp_path / "d") is True
    assert pathstate.probe_dir(tmp_path / "f") is False
    real_stat = os.stat

    def stat(path, *a, **kw):
        if os.fspath(path).endswith("locked"):
            raise PermissionError(13, "Permission denied", os.fspath(path))
        return real_stat(path, *a, **kw)

    monkeypatch.setattr(os, "stat", stat)
    assert pathstate.probe(tmp_path / "locked") is None
    assert pathstate.probe_dir(tmp_path / "locked") is None

"""Which installed copy of lamboot-inspect runs when there are two.

flexibility: an installed copy hands over to a newer installed copy, wherever
  PATH found it first.
security: a copy run from a source tree never hands over, a directory that
  root doesn't own or that others can write is never chosen, and an older or
  equal copy is never chosen.
"""
import importlib.machinery
import importlib.util
import os
import pathlib

import pytest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "lamboot-inspect"


@pytest.fixture()
def entry():
    loader = importlib.machinery.SourceFileLoader("lamboot_inspect_entry", str(SCRIPT))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


def make_copy(root: pathlib.Path, name: str, version: str) -> str:
    d = root / name
    (d / "lamboot_inspect").mkdir(parents=True)
    (d / "lamboot-inspect").write_text("#!/usr/bin/env python3\n")
    (d / "lamboot_inspect" / "__init__.py").write_text(f'__version__ = "{version}"\n')
    d.chmod(0o755)
    return str(d)


@pytest.fixture()
def as_root(monkeypatch):
    """Make the test's own directories look root-owned."""
    real = os.stat

    def fake(path, *a, **k):
        st = real(path, *a, **k)
        return os.stat_result((st.st_mode, st.st_ino, st.st_dev, st.st_nlink, 0, 0,
                               st.st_size, st.st_atime, st.st_mtime, st.st_ctime))

    monkeypatch.setattr(os, "stat", fake)


def test_flex_a_newer_installed_copy_is_chosen(entry, tmp_path, as_root):
    old = make_copy(tmp_path, "tools", "0.16.5")
    new = make_copy(tmp_path, "lamboot", "0.17.0")
    assert entry._newer_installed_copy(old, (old, new)) == new


def test_sec_an_older_or_equal_copy_is_not_chosen(entry, tmp_path, as_root):
    new = make_copy(tmp_path, "lamboot", "0.17.0")
    old = make_copy(tmp_path, "tools", "0.16.5")
    same = make_copy(tmp_path, "local", "0.17.0")
    assert entry._newer_installed_copy(new, (new, old, same)) is None


def test_flex_versions_compare_as_numbers(entry, tmp_path, as_root):
    a = make_copy(tmp_path, "a", "0.9.0")
    b = make_copy(tmp_path, "b", "0.17.0")
    assert entry._newer_installed_copy(a, (a, b)) == b


def test_sec_a_copy_outside_the_install_dirs_never_hands_over(entry, tmp_path, as_root):
    src = make_copy(tmp_path, "checkout", "0.1.0")
    new = make_copy(tmp_path, "lamboot", "0.17.0")
    assert entry._newer_installed_copy(src, (new,)) is None


def test_sec_a_directory_root_does_not_own_is_ignored(entry, tmp_path):
    old = make_copy(tmp_path, "tools", "0.16.5")
    new = make_copy(tmp_path, "lamboot", "0.17.0")
    if os.geteuid() == 0:
        pytest.skip("the test's directories are root's own when run as root")
    assert entry._copy_version(new) is None
    assert entry._newer_installed_copy(old, (old, new)) is None


def test_sec_a_directory_others_can_write_is_ignored(entry, tmp_path, as_root):
    old = make_copy(tmp_path, "tools", "0.16.5")
    new = make_copy(tmp_path, "lamboot", "0.17.0")
    pathlib.Path(new).chmod(0o777)
    assert entry._newer_installed_copy(old, (old, new)) is None


def test_the_tool_reports_the_umbrella_version():
    import re
    import lamboot_inspect

    root = SCRIPT.parents[1]
    umbrella = re.search(r'^readonly LAMBOOT_VERSION="([^"]+)"',
                         (root / "tools" / "lamboot-install").read_text(), re.M).group(1)
    assert lamboot_inspect.__version__ == umbrella


def test_sec_a_running_copy_root_does_not_own_keeps_running(entry, tmp_path, monkeypatch):
    """Its own directory failing the ownership test must not make it yield
    to an older copy that passes it."""
    here = make_copy(tmp_path, "lamboot", "0.17.0")
    older = make_copy(tmp_path, "tools", "0.9.0")
    real = os.stat

    def fake(path, *a, **k):
        st = real(path, *a, **k)
        uid = 1000 if str(path) == here else 0
        return os.stat_result((st.st_mode, st.st_ino, st.st_dev, st.st_nlink, uid, 0,
                               st.st_size, st.st_atime, st.st_mtime, st.st_ctime))

    monkeypatch.setattr(os, "stat", fake)
    assert entry._newer_installed_copy(here, (here, older)) is None

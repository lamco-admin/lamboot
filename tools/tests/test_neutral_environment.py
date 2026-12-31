"""Guards for the neutral environment conftest.py gives the Python tests."""
import os
import resource
import shutil


def test_home_and_xdg_directories_are_the_sessions_own():
    for name in ("HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME",
                 "XDG_DATA_HOME", "XDG_RUNTIME_DIR"):
        assert "lbt-env." in os.environ[name], name
        assert os.path.isdir(os.environ[name])


def test_locale_time_zone_and_umask_are_fixed():
    assert os.environ["LC_ALL"] == "C.UTF-8"
    assert os.environ["TZ"] == "UTC"
    mask = os.umask(0o022)
    assert mask == 0o022


def test_library_is_the_checkouts_and_no_installed_tool_is_reachable():
    here = os.path.dirname(os.path.realpath(__file__))
    assert os.environ["LAMBOOT_LIB_DIR"] == os.path.realpath(os.path.join(here, "..", "..", "lib"))
    for tool in ("lamboot-install", "lamboot-inspect", "lamboot-kernel-hook"):
        assert shutil.which(tool) is None, tool


def test_nothing_the_session_starts_writes_a_core_file():
    assert resource.getrlimit(resource.RLIMIT_CORE) == (0, 0)

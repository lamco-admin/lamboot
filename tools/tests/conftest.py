"""Suite-wide safety for the Python tests: see the power fence beside the bats
suites (power-fence.bash / power_fence.bash).

The tests run the tools as subprocesses. A tool that reaches a real systemctl,
reboot or shutdown would act on the machine the tests run on, so stand-ins for
those commands go first on PATH for the whole session, and the session does not
start on a machine marked as not for tests.
"""
import atexit
import glob
import os
import resource
import shutil
import subprocess
import tempfile
import time

import pytest

_HERE = os.path.dirname(os.path.realpath(__file__))
_FENCE = os.path.join(_HERE, "power_fence.bash")


def _no_tests_reason():
    for path in ("/etc/lamboot-tools/no-tests",
                 os.path.expanduser("~/.config/lamboot-tools/no-tests"),
                 os.environ.get("LBT_NO_TESTS_EXTRA", "")):
        if path and os.path.exists(path):
            with open(path, errors="replace") as handle:
                return "%s: %s" % (path, handle.readline().strip())
    return None


def _neutral_environment():
    """The environment tools/tests/neutral_env.bash gives the bats suites: nothing
    of the developer's account or machine reaches a test or the tool it runs."""
    base = tempfile.mkdtemp(prefix="lbt-env.")
    home = os.path.join(base, "home")
    dirs = {"HOME": home,
            "XDG_CONFIG_HOME": os.path.join(home, ".config"),
            "XDG_STATE_HOME": os.path.join(home, ".local", "state"),
            "XDG_CACHE_HOME": os.path.join(home, ".cache"),
            "XDG_DATA_HOME": os.path.join(home, ".local", "share"),
            "XDG_RUNTIME_DIR": os.path.join(base, "run")}
    for name, path in dirs.items():
        os.makedirs(path, mode=0o700, exist_ok=True)
        os.environ[name] = path
    os.environ.update(LC_ALL="C.UTF-8", LANG="C.UTF-8", TZ="UTC",
                      LAMBOOT_LIB_DIR=os.path.realpath(os.path.join(_HERE, "..", "..", "lib")))
    os.environ.pop("LANGUAGE", None)
    time.tzset()
    os.umask(0o022)
    path = []
    checkout = os.path.realpath(os.path.join(_HERE, "..", "..")) + os.sep
    for number, directory in enumerate(filter(None, os.environ["PATH"].split(os.pathsep))):
        real = os.path.realpath(directory)
        if not (real + os.sep).startswith(checkout) and glob.glob(os.path.join(real, "lamboot-*")):
            directory = os.path.join(base, "shadow", str(number))
            os.makedirs(directory)
            for name in os.listdir(real):
                if not name.startswith("lamboot-"):
                    os.symlink(os.path.join(real, name), os.path.join(directory, name))
        path.append(directory)
    os.environ["PATH"] = os.pathsep.join(path)
    atexit.register(shutil.rmtree, base, ignore_errors=True)


def pytest_sessionstart(session):
    why = _no_tests_reason()
    if why:
        pytest.exit("This machine is marked as not for tests, so the tests do not start (%s). "
                    "Run them in a test VM." % why, returncode=3)
    # A tool that aborts under a test writes no core file.
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    _neutral_environment()
    if os.environ.get("LBT_POWER_FENCE_DIR"):
        return
    fence_dir = tempfile.mkdtemp(prefix="lbt-fence.")
    subprocess.run(["bash", "-c", 'source "$1" && lbt_power_fence_install "$2"', "_", _FENCE, fence_dir],
                   check=True, stdin=subprocess.DEVNULL)
    os.environ["LBT_POWER_FENCE_DIR"] = fence_dir
    os.environ["LBT_POWER_FENCE_LOG"] = os.path.join(fence_dir, "power-fence.log")
    os.environ["PATH"] = fence_dir + os.pathsep + os.environ.get("PATH", "")
    session.config._lbt_fence_dir = fence_dir


def pytest_sessionfinish(session, exitstatus):
    fence_dir = getattr(session.config, "_lbt_fence_dir", None)
    if fence_dir:
        subprocess.run(["rm", "-rf", "--", fence_dir], check=False)

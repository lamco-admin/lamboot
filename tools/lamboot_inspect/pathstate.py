"""Telling a path that isn't there from one this user may not look at.

Python 3.14 made Path.exists(), is_dir() and is_file() answer False for every
OSError, so a permission failure reads as "absent" there, where older versions
raised it for some paths. The ESP is usually mounted umask=0077, so for a normal
user the mount point is visible and nothing below it is, and "absent" would end
in "nothing to judge" instead of "requires root". These helpers stat the path
themselves and keep the three answers apart on every Python.
"""
from __future__ import annotations

import errno
import os
import stat
from typing import Optional

_ABSENT = (errno.ENOENT, errno.ENOTDIR, errno.ELOOP, errno.ENAMETOOLONG)


def _stat_result(path) -> "Optional[os.stat_result]":
    """The stat of PATH; None when it is absent. PermissionError propagates."""
    try:
        return os.stat(path)
    except PermissionError:
        raise
    except OSError as e:
        if e.errno in (errno.EACCES, errno.EPERM):
            raise PermissionError(e.errno, e.strerror, os.fspath(path)) from e
        if e.errno in _ABSENT or isinstance(e, (FileNotFoundError, NotADirectoryError)):
            return None
        raise


def probe(path) -> Optional[bool]:
    """True when PATH exists, False when it doesn't, None when this user may not look."""
    try:
        return _stat_result(path) is not None
    except PermissionError:
        return None
    except OSError:
        return False


def probe_dir(path) -> Optional[bool]:
    """True for a directory, False for anything else or nothing, None when this user may not look."""
    try:
        st = _stat_result(path)
    except PermissionError:
        return None
    except OSError:
        return False
    return st is not None and stat.S_ISDIR(st.st_mode)

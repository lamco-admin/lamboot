"""The trust-event vocabulary lamboot-inspect understands.

The names come from ``trust_events.json``, generated from lamboot-core's source
by ``tools/gen-trust-events.py``; nothing here lists an event by hand except the
judgment of the few that mean something went wrong. A name in the log that the
list doesn't hold is "unknown" and is reported at info level: an older inspect
reading a newer LamBoot's log isn't an error.

Four kinds of name:

* ``emitted``  - core can write it
* ``reserved`` - the spec names it and core doesn't emit it yet ("reserved by spec")
* ``alias``    - an older spelling of an emitted name (``driver_loaded``)
* ``unknown``  - none of the above
"""
from __future__ import annotations

import json
import pathlib
import re
from typing import Optional

LIST_FILE = pathlib.Path(__file__).with_name("trust_events.json")

LOAD_ERROR: Optional[str] = None


def _load() -> dict:
    global LOAD_ERROR
    try:
        return json.loads(LIST_FILE.read_text(encoding="utf-8"))
    except (OSError, ValueError) as e:
        # A damaged install must not stop the logs being read; every event then
        # reads as unknown and the CLI says why.
        LOAD_ERROR = f"{LIST_FILE.name}: {e}"
        return {"events": {"emitted": [], "reserved_by_spec": [], "aliases": {}},
                "verified_via": {"emitted": [], "reserved_by_spec": []}}


_DATA = _load()

EMITTED = frozenset(_DATA["events"]["emitted"])
RESERVED = frozenset(r["name"] for r in _DATA["events"]["reserved_by_spec"])
ALIASES = dict(_DATA["events"]["aliases"])
VERIFIED_VIA = tuple(_DATA["verified_via"]["emitted"]) + tuple(_DATA["verified_via"]["reserved_by_spec"])

# The events whose name says the step failed or was refused. A boot with one of
# these in it did not go the way the operator asked.
FAILURE_EVENTS = frozenset(
    {
        "image_load_failed",
        "kernel_load_failed",
        "policy_invalid",
        "legacy_driver_rejected",
        "kernel_sb_db_rejected",
        "secure_boot_required_unmet",
    }
)

# Degraded but not fatal: the boot went on, and an operator should know.
WARNING_EVENTS = frozenset(
    {
        "bls_entry_invalid",
        "bls_entry_read_failed",
        "bls_duplicate_filename",
        "boot_entry_self_install_failed",
        "crash_counter_clear_failed",
        "crash_loop_entry_set_aside",
        "xbootldr_mount_failed",
        "native_pe_always_refused",
        "wx_attributes_failed",
        "volume_shorter_than_filesystem",
        "cohort_split_detected",
        "iso_native_load_fallback",
        "kernel_native_load_fallback",
    }
)

# Core tries candidate logical-volume names and logs one lvm_lv_open_failed per
# miss, so these reasons are the search running, not a fault.
_LV_MISS_REASONS = frozenset({"no_such_lv", "other_pv"})


def canonical(name: str) -> str:
    return ALIASES.get(name, name)


def status_of(name: str) -> str:
    if name in EMITTED:
        return "emitted"
    if name in ALIASES:
        return "alias"
    if name in RESERVED:
        return "reserved"
    return "unknown"


def is_known(name: str) -> bool:
    return status_of(name) != "unknown"


def judge(name: str, note: str = "") -> Optional[str]:
    """``"fail"``, ``"warn"`` or None for an event name and its note."""
    name = canonical(name)
    if name in FAILURE_EVENTS:
        return "fail"
    if name in WARNING_EVENTS:
        return "warn"
    if name == "lvm_lv_open_failed":
        reason = re.search(r"\breason=(\w+)", note or "")
        return None if reason and reason.group(1) in _LV_MISS_REASONS else "warn"
    return None

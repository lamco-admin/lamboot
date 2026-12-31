"""Redaction for the bug-report bundle.

``dump`` redacts by default because the bundle is made to be sent. The rules take
out what identifies a machine or a person and keep what a LamBoot bug needs:
event names, reasons, and the SHA-256 of binaries are never touched.

Each distinct value becomes a token derived from a per-bundle random salt, so two
mentions of one filesystem UUID are still the same token inside a bundle (a
developer can follow it from the trust log to ``lsblk``), while the same UUID
in another bundle gets a different token. The salt isn't kept.
"""
from __future__ import annotations

import hashlib
import os
import re
from typing import Optional

_UUID = re.compile(r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b")
# FAT volume ids (1A2B-3C4D) only appear in blkid and lsblk output, where they
# are labelled; elsewhere the shape is too common to take.
_VFAT_ID = re.compile(r"(?<![0-9A-Za-z-])[0-9A-F]{4}-[0-9A-F]{4}(?![0-9A-Za-z-])")
_CMDLINE_VALUE = re.compile(
    r"(?<![\w.])(?P<key>root|resume|resume_offset|rd\.luks\.\w+|luks\.\w+|cryptdevice|rd\.lvm\.lv|rd\.md\.uuid)=(?P<value>\S+)"
)
_MOK_SUBJECT = re.compile(r"^(?P<lead>[ \t]*(?:Subject|Issuer):[ \t]*)(?P<value>\S.*)$", re.M)
_MOK_SERIAL_INLINE = re.compile(r"^(?P<lead>[ \t]*Serial Number:[ \t]*)(?P<value>\S.*)$", re.M)
_HEX_RUN = re.compile(r"^\s*[0-9a-fA-F]{2}(?::[0-9a-fA-F]{2})+\s*$")

TABLE_PROBES = ("system/lsblk.txt", "system/blkid.txt")


class Redactor:
    def __init__(self, *, hostname: str, machine_id: str, salt: Optional[bytes] = None) -> None:
        self._salt = salt if salt is not None else os.urandom(16)
        self._hostnames = sorted((h for h in {hostname, hostname.split(".")[0]} if len(h) >= 3), key=len, reverse=True)
        self._machine_id = machine_id.strip().lower() if len(machine_id.strip()) >= 16 else ""
        self.counts: dict = {}

    def _token(self, kind: str, value: str) -> str:
        digest = hashlib.sha256(self._salt + kind.encode() + b"\0" + value.lower().encode()).hexdigest()
        return f"<{kind}-{digest[:8]}>"

    def _hit(self, rule: str, n: int = 1) -> None:
        self.counts[rule] = self.counts.get(rule, 0) + n

    def text(self, text: str, *, name: str = "", vfat: Optional[bool] = None) -> str:
        text = _CMDLINE_VALUE.sub(lambda m: self._swap("cmdline-value", "value", m, m.group("key") + "=", m.group("value")), text)
        text = self._mok(text)
        if self._machine_id:
            text = re.sub(re.escape(self._machine_id), lambda m: self._swap_plain("machine-id", "machine", m.group(0)), text, flags=re.I)
        for host in self._hostnames:
            text = re.sub(rf"(?<![0-9A-Za-z]){re.escape(host)}(?![0-9A-Za-z])",
                          lambda m: self._swap_plain("hostname", "host", m.group(0)), text, flags=re.I)
        text = _UUID.sub(lambda m: self._swap_plain("uuid", "uuid", m.group(0)), text)
        if name in TABLE_PROBES if vfat is None else vfat:
            text = _VFAT_ID.sub(lambda m: self._swap_plain("fat-volume-id", "volid", m.group(0)), text)
        return text

    def data(self, raw: bytes, *, name: str = "", vfat: Optional[bool] = None) -> bytes:
        return self.text(raw.decode("utf-8", errors="surrogateescape"), name=name, vfat=vfat).encode(
            "utf-8", errors="surrogateescape")

    def rules(self) -> list:
        return [{"rule": rule, "replacements": n} for rule, n in sorted(self.counts.items())]

    def _swap(self, rule: str, kind: str, m, lead: str, value: str) -> str:
        self._hit(rule)
        return lead + self._token(kind, value)

    def _swap_plain(self, rule: str, kind: str, value: str) -> str:
        self._hit(rule)
        return self._token(kind, value)

    def _mok(self, text: str) -> str:
        text = _MOK_SUBJECT.sub(
            lambda m: self._swap("mok-subject", "subject", m, m.group("lead"), m.group("value").strip()), text)
        text = _MOK_SERIAL_INLINE.sub(
            lambda m: self._swap("mok-serial", "serial", m, m.group("lead"), m.group("value").strip()), text)
        lines = text.split("\n")
        for i in range(1, len(lines)):
            if _HEX_RUN.match(lines[i]) and lines[i - 1].strip() == "Serial Number:":
                indent = lines[i][: len(lines[i]) - len(lines[i].lstrip())]
                lines[i] = indent + self._token("serial", lines[i].strip())
                self._hit("mok-serial")
        return "\n".join(lines)

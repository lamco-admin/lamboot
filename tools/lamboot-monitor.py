#!/usr/bin/python3 -I
"""
lamboot-pve-monitor: boot health of the LamBoot guests on this Proxmox node.

Reads the LamBoot UEFI variables from each OVMF VM's efidisk without writing
to the VM or the disk, prints a table, one line of JSON or Prometheus text, and
sends a webhook when a VM enters or leaves the critical state or the node's
VM list or firmware drifts: once per change, not once per poll.

Usage:
    lamboot-pve-monitor [--json | --format table|json|prom] [--output FILE]
                    [--webhook URL] [--threshold N] [--vmid N | --all]
                    [--watch [SECONDS]] [--exit-code] [--syslog]
    lamboot-pve-monitor --vars-file FILE [--json] [--exit-code]

Needs root on a real node: efidisks are root-owned block devices or images,
and the pid files and sockets under /var/run/qemu-server are root-only. It
needs only read access, so the systemd unit keeps CAP_DAC_READ_SEARCH and drops
every other capability.
"""

import argparse
import fcntl
import json
import os
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import urllib.error
import urllib.request
import uuid
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Optional


def _test_root() -> str:
    # The override re-roots every path and every command lookup, so honoring it
    # for root would let a caller's environment redirect what a root process
    # reads and runs. Only an unprivileged test run may use it.
    root = os.environ.get("LAMBOOT_MONITOR_TEST_ROOT", "")
    if root and os.path.isabs(root) and os.getuid() != 0 and os.geteuid() != 0:
        return root
    return ""


ROOT = _test_root()
CONF_DIR = ROOT + "/etc/pve/qemu-server"
RUN_DIR = ROOT + "/var/run/qemu-server"
PROC_DIR = ROOT + "/proc" if ROOT else "/proc"
STATE_DIR = ROOT + "/var/lib/lamboot-monitor"
FLEET_TOML_PATH = ROOT + "/etc/lamboot/fleet.toml"
TOOL_DIRS = (
    [ROOT + "/bin"]
    if ROOT
    else ["/usr/sbin", "/usr/bin", "/sbin", "/bin", "/usr/local/sbin", "/usr/local/bin"]
)
TOOL_ENV = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C", "LANG": "C"}

# LamBoot vendor GUID: 4C414D42-4F4F-5400-0000-000000000001
LAMBOOT_GUID = "4c414d42-4f4f-5400-0000-000000000001"

STATE_NAMES = {0: "Fresh", 1: "Booting", 2: "BootedOK", 3: "CrashLoop"}
DEFAULT_THRESHOLD = 3

# An efidisk is 528 KiB (4m) or 4 MiB on LVM; anything bigger is a volume
# that isn't one, and reading it whole would only waste memory.
MAX_EFIDISK = 16 * 1024 * 1024
MAX_CONFIG = 1024 * 1024
TOOL_TIMEOUT = 15
TOOL_OUTPUT_CAP = 1024 * 1024

NV_DATA_GUID = uuid.UUID("fff12b8d-7696-4c8b-a985-2747075b4f50").bytes_le
AUTH_VARS_GUID = uuid.UUID("aaf32c78-947b-439a-a180-2e144ec37792").bytes_le
FFS_GUID = uuid.UUID("8c8ce578-8a3d-4f1c-9935-896185c32dd3").bytes_le
LAMBOOT_GUID_BYTES = uuid.UUID(LAMBOOT_GUID).bytes_le

VOLID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*:[A-Za-z0-9][A-Za-z0-9._/-]*$")
SECTION_RE = re.compile(r"^\[.*\]\s*$")
KEY_RE = re.compile(r"^([A-Za-z][A-Za-z0-9_]*):[ \t]*(.*?)[ \t]*$")
CONTROL_RE = re.compile(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]")


@dataclass
class VmHealth:
    vmid: int
    name: str
    state: str
    crash_count: Optional[int]
    last_entry: str
    timestamp: str
    version: str
    status: str  # healthy, warning, critical, unknown, unreadable
    qmp_status: str = "unknown"
    state_code: Optional[int] = None
    success_seen: Optional[bool] = None
    reason: str = ""
    parser: str = ""


class Unreadable(Exception):
    pass


def safe_text(value: object, limit: int = 200) -> str:
    """Text that can't forge a log line or drive a terminal."""
    text = CONTROL_RE.sub("?", str(value))
    return text if len(text) <= limit else text[: limit - 1] + "?"


def warn(message: str) -> None:
    print(f"lamboot-monitor: {safe_text(message, 400)}", file=sys.stderr)


def hostname() -> str:
    try:
        with open(ROOT + "/proc/sys/kernel/hostname", "rb") as f:
            return safe_text(f.read(256).decode("utf-8", "replace").strip()) or "unknown"
    except OSError:
        return "unknown"


# ── tools ────────────────────────────────────────────────────────────────────


def tool_is_trusted(path: str) -> bool:
    try:
        st = os.stat(path)
    except OSError:
        return False
    return (
        stat.S_ISREG(st.st_mode)
        and st.st_uid in (0, os.geteuid())
        and not st.st_mode & 0o022
    )


def find_tool(name: str) -> Optional[str]:
    for directory in TOOL_DIRS:
        candidate = os.path.join(directory, name)
        if os.access(candidate, os.X_OK) and tool_is_trusted(candidate):
            return candidate
    return None


def run_tool(argv: list, timeout: int = TOOL_TIMEOUT) -> tuple:
    """(returncode, stdout bytes) from a command run without a shell, from /,
    with a scrubbed environment and its own process group; (None, b"") when it
    can't be started, hangs or prints more than the cap."""
    try:
        proc = subprocess.Popen(
            argv,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=TOOL_ENV,
            cwd="/",
            start_new_session=True,
        )
    except OSError:
        return None, b""
    try:
        out, _ = proc.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(proc.pid, signal.SIGKILL)
        proc.communicate()
        return None, b""
    if len(out) > TOOL_OUTPUT_CAP:
        return None, b""
    return proc.returncode, out


# ── VM configuration ─────────────────────────────────────────────────────────


def parse_vm_config(text: str) -> dict:
    """The current settings of a VM config: only the part before the first
    section header (a [PENDING] or snapshot section holds other values), no
    comment lines (the VM's notes), keys anchored to the start of the line."""
    values = {}
    # Not splitlines(): it also splits on U+2028 and friends, which a note can
    # carry, and the second half of that note would then look like a setting.
    for line in text.split("\n"):
        line = line.rstrip("\r")
        if SECTION_RE.match(line):
            break
        if not line or line.startswith("#"):
            continue
        match = KEY_RE.match(line)
        if match:
            values[match.group(1)] = match.group(2)
    return values


def scan_configs(only: Optional[int] = None) -> list:
    """Every VM on the node, OVMF or not: {vmid, name, bios, template, efidisk}.
    The BIOS ones matter to the drift events (a VM that went back to SeaBIOS)."""
    conf_dir = Path(CONF_DIR)
    # Path.is_dir() answers False for a permission failure on Python 3.14, so
    # a normal user would be told this isn't a Proxmox host.
    try:
        listing = sorted(os.scandir(conf_dir), key=lambda e: e.name)
    except PermissionError:
        print(f"ERROR: can't read {CONF_DIR}: run it as root", file=sys.stderr)
        sys.exit(1)
    except OSError:
        print("ERROR: Not a Proxmox host (no /etc/pve/qemu-server)", file=sys.stderr)
        sys.exit(1)

    vms = []
    for conf_file in (Path(e.path) for e in listing):
        match = re.fullmatch(r"([1-9][0-9]{2,8})\.conf", conf_file.name)
        if not match:
            continue
        vmid = int(match.group(1))
        if only is not None and vmid != only:
            continue
        try:
            with open(conf_file, "rb") as f:
                text = f.read(MAX_CONFIG).decode("utf-8", "replace")
        except OSError as e:
            warn(f"can't read the config of VM {vmid}: {e.strerror}")
            continue

        config = parse_vm_config(text)
        vms.append(
            {
                "vmid": vmid,
                "name": safe_text(config.get("name") or f"VM {vmid}", 64),
                "bios": config.get("bios") or "seabios",
                "template": config.get("template") == "1",
                "efidisk": config.get("efidisk0", "").split(",")[0],
            }
        )
    return vms


def find_ovmf_vms(configs: list) -> list:
    return [
        {"vmid": c["vmid"], "name": c["name"], "efidisk": c["efidisk"]}
        for c in configs
        if c["bios"] == "ovmf" and not c["template"] and c["efidisk"]
    ]


# ── reading the efidisk ──────────────────────────────────────────────────────


def volume_belongs_to(vmid: int, volid: str) -> bool:
    volume = volid.split(":", 1)[1]
    return bool(
        re.search(rf"(^|/)(vm|base)-{vmid}-", volume) or volume.startswith(f"{vmid}/")
    )


def resolve_efidisk_path(vmid: int, spec: str) -> str:
    """The file or device behind an efidisk0 value, or Unreadable with the
    reason. The volume must be this VM's own: a value copied from another VM's
    config would otherwise aim a root process at that VM's disk."""
    if not VOLID_RE.match(spec):
        raise Unreadable("efidisk0 isn't a storage:volume id")
    if not volume_belongs_to(vmid, spec):
        raise Unreadable("efidisk0 names a volume that belongs to another VM")
    pvesm = find_tool("pvesm")
    if not pvesm:
        raise Unreadable("pvesm not found")
    rc, out = run_tool([pvesm, "path", spec], timeout=10)
    if rc != 0:
        raise Unreadable("pvesm can't resolve the volume (storage inactive or volume missing)")
    path = out.decode("utf-8", "replace").strip()
    if not path.startswith("/") or "\n" in path:
        raise Unreadable("the volume isn't a file or block device on this host")
    return path


def open_volume(path: str) -> tuple:
    """(fd, size) of a regular file or block device, opened read-only. A FIFO
    or a device that blocks is refused before anything is read from it."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_CLOEXEC | os.O_NONBLOCK)
    except OSError as e:
        raise Unreadable(f"can't open the volume: {e.strerror}")
    try:
        st = os.fstat(fd)
        if not (stat.S_ISREG(st.st_mode) or stat.S_ISBLK(st.st_mode)):
            raise Unreadable("the volume isn't a regular file or block device")
        size = os.lseek(fd, 0, os.SEEK_END)
        os.lseek(fd, 0, os.SEEK_SET)
        return fd, size
    except OSError as e:
        os.close(fd)
        raise Unreadable(f"can't read the volume: {e.strerror}")
    except Unreadable:
        os.close(fd)
        raise


def read_raw_once(path: str) -> bytes:
    fd, size = open_volume(path)
    try:
        if size > MAX_EFIDISK:
            raise Unreadable(f"the volume is {size} bytes, too big to be an efidisk")
        chunks = []
        remaining = size
        while remaining > 0:
            chunk = os.read(fd, min(remaining, 1 << 20))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
        return b"".join(chunks)
    except OSError as e:
        raise Unreadable(f"can't read the volume: {e.strerror}")
    finally:
        os.close(fd)


def convert_qcow2_once(path: str, workdir: str) -> bytes:
    qemu_img = find_tool("qemu-img")
    if not qemu_img:
        raise Unreadable("qemu-img not found, needed for a qcow2 efidisk")
    fd, _ = open_volume(path)
    try:
        header = os.read(fd, 32)
    finally:
        os.close(fd)
    if len(header) < 32:
        raise Unreadable("the qcow2 header is cut short")
    virtual_size = struct.unpack(">Q", header[24:32])[0]
    if virtual_size > MAX_EFIDISK:
        raise Unreadable("the qcow2 image is too big to be an efidisk")
    out_path = os.path.join(workdir, "efidisk.raw")
    # -U (force share) reads an image a running QEMU holds open without
    # taking its write lock; the source is opened read-only either way.
    rc, _ = run_tool([qemu_img, "convert", "-U", "-f", "qcow2", "-O", "raw", path, out_path])
    if rc != 0:
        raise Unreadable("qemu-img couldn't read the qcow2 efidisk")
    return read_raw_once(out_path)


def read_efidisk(path: str) -> bytes:
    """A copy of the NVRAM image, read twice and compared: QEMU may be
    rewriting a variable while a running VM's store is read, and a copy that
    two reads agree on is not a torn one."""
    fd, _ = open_volume(path)
    try:
        magic = os.read(fd, 4)
    except OSError as e:
        raise Unreadable(f"can't read the volume: {e.strerror}")
    finally:
        os.close(fd)
    workdir = None
    try:
        if magic == b"QFI\xfb":
            workdir = tempfile.mkdtemp(prefix="read-", dir=STATE_DIR if os.path.isdir(STATE_DIR) else None)
            read_once = lambda: convert_qcow2_once(path, workdir)  # noqa: E731
        else:
            read_once = lambda: read_raw_once(path)  # noqa: E731
        previous = read_once()
        for _ in range(3):
            current = read_once()
            if current == previous:
                return current
            previous = current
            time.sleep(0.05)
        raise Unreadable("the efidisk kept changing while it was read")
    finally:
        if workdir:
            shutil.rmtree(workdir, ignore_errors=True)


# ── the variable store ───────────────────────────────────────────────────────


def parse_varstore(data: bytes) -> dict:
    """LamBoot's variables ({name: bytes}) from an EDK II variable store.

    Only a variable whose state byte says "added" (0x3f) counts: a deleted or
    superseded one stays in the store until the firmware reclaims the space.
    The data length comes from the header, so a value needs no terminator."""
    offset = 0
    while True:
        if offset + 64 >= len(data):
            raise Unreadable("no EDK II variable store in the volume")
        volume_guid = data[offset + 16 : offset + 32]
        if volume_guid == NV_DATA_GUID:
            break
        if volume_guid == FFS_GUID:
            # A file-system volume wrapping the store: skip it by its own length.
            skip = struct.unpack_from("<Q", data, offset + 32)[0]
            offset += skip if skip > 0 else 1024
        else:
            offset += 1024

    volume_len, signature, _attr, header_len = struct.unpack_from("<QLLH", data, offset + 32)
    if signature != 0x4856465F or volume_len < header_len:
        raise Unreadable("the volume isn't a firmware volume")
    start = offset + header_len
    if start + 28 > len(data) or data[start : start + 16] != AUTH_VARS_GUID:
        raise Unreadable("unknown variable store type")
    size, store_format, store_state = struct.unpack_from("<LBB", data, start + 16)
    if store_format != 0x5A or store_state != 0xFE:
        raise Unreadable("the variable store isn't formatted and healthy")

    end = min(start + size, len(data))
    pos = start + 28
    found = {}
    while pos + 60 <= end:
        magic, state = struct.unpack_from("<HB", data, pos)
        if magic != 0x55AA:
            break
        name_size, data_size = struct.unpack_from("<LL", data, pos + 36)
        body = pos + 60
        if name_size > 4096 or data_size > 65536 or body + name_size + data_size > end:
            break
        if state == 0x3F and data[pos + 44 : pos + 60] == LAMBOOT_GUID_BYTES:
            name = data[body : body + name_size].decode("utf-16-le", "replace").rstrip("\x00")
            found[name] = data[body + name_size : body + name_size + data_size]
        pos = (body + name_size + data_size + 3) & ~3
    return found


def virt_fw_vars_variables(data: bytes) -> dict:
    """The same variables through `virt-fw-vars --output-json`, run on a
    private copy so the tool never sees the live volume."""
    tool = find_tool("virt-fw-vars")
    if not tool:
        raise Unreadable("virt-fw-vars not found")
    workdir = tempfile.mkdtemp(prefix="vfw-", dir=STATE_DIR if os.path.isdir(STATE_DIR) else None)
    try:
        copy = os.path.join(workdir, "efidisk.fd")
        out_json = os.path.join(workdir, "vars.json")
        with open(copy, "wb") as f:
            f.write(data)
        rc, _ = run_tool([tool, "-i", copy, "--output-json", out_json])
        if rc != 0:
            raise Unreadable("virt-fw-vars couldn't read the variable store")
        try:
            with open(out_json, "rb") as f:
                dump = json.loads(f.read(TOOL_OUTPUT_CAP))
            return {
                v["name"]: bytes.fromhex(v["data"])
                for v in dump["variables"]
                if str(v.get("guid", "")).lower() == LAMBOOT_GUID
            }
        except (OSError, ValueError, KeyError, TypeError):
            raise Unreadable("virt-fw-vars wrote output that isn't a variable dump")
    finally:
        shutil.rmtree(workdir, ignore_errors=True)


def extract_variables(data: bytes, parser: str) -> tuple:
    """(variables, parser used). virt-fw-vars first when it's installed; the
    built-in reader when it isn't or when it can't read the store."""
    if parser in ("auto", "virt-fw-vars"):
        try:
            return virt_fw_vars_variables(data), "virt-fw-vars"
        except Unreadable as e:
            if parser == "virt-fw-vars":
                raise
            if "not found" not in str(e):
                warn(f"{e}; using the built-in reader")
    return parse_varstore(data), "builtin"


def decode_u8(raw: Optional[bytes]) -> Optional[int]:
    return raw[0] if raw else None


def decode_timestamp(raw: Optional[bytes]) -> str:
    if not raw or len(raw) < 7:
        return "unknown"
    year, month, day, hour, minute, second = struct.unpack_from("<HBBBBB", raw)
    if not (2000 < year < 2200 and 1 <= month <= 12 and 1 <= day <= 31 and hour < 24 and minute < 60 and second < 60):
        return "unknown"
    return f"{year:04d}-{month:02d}-{day:02d}T{hour:02d}:{minute:02d}:{second:02d}"


def assess_health(variables: dict, threshold: int = DEFAULT_THRESHOLD) -> VmHealth:
    """Judge by the crash counter against the threshold, as the loader does.

    The loader never writes state 3, so it isn't what makes a VM critical. A
    counter only means crashes when the guest has reported a good boot at
    least once (LamBootSuccessSeen); on a guest that never marks boots good it
    climbs on every boot, and that VM is reported unknown, not critical."""
    state_code = decode_u8(variables.get("LamBootState"))
    state_code = 0 if state_code is None else state_code
    crash = decode_u8(variables.get("LamBootCrashCount")) or 0
    success_seen = decode_u8(variables.get("LamBootSuccessSeen")) == 1

    raw_version = variables.get("LamBootVersion")
    if raw_version and len(raw_version) >= 4:
        packed = struct.unpack_from("<I", raw_version)[0]
        version = f"{(packed >> 16) & 0xFF}.{(packed >> 8) & 0xFF}.{packed & 0xFF}"
    else:
        version = "unknown"

    entry = variables.get("LamBootLastEntry")
    last_entry = safe_text(entry.decode("utf-8", "replace").rstrip("\x00"), 128) if entry else "unknown"

    reason = ""
    unseen = "success reporting not seen: the counter may count boots nobody marked good"
    if crash >= threshold:
        if success_seen:
            status, reason = "critical", f"crash counter {crash} reached the threshold {threshold}"
        else:
            status, reason = "unknown", unseen
    elif crash > 0:
        if success_seen:
            status, reason = "warning", f"crash counter {crash}, threshold {threshold}"
        else:
            status, reason = "unknown", unseen
    elif state_code == 3:
        status, reason = "warning", "state 3 is stored; the loader never writes it, so the counter decides"
    elif state_code == 1:
        if success_seen:
            status, reason = "warning", "the last boot didn't finish, or is in progress"
        else:
            status, reason = "unknown", unseen
    else:
        status = "healthy"

    return VmHealth(
        vmid=0,
        name="",
        state=STATE_NAMES.get(state_code, f"Unknown({state_code})"),
        crash_count=crash,
        last_entry=last_entry,
        timestamp=decode_timestamp(variables.get("LamBootTimestamp")),
        version=version,
        status=status,
        state_code=state_code,
        success_seen=success_seen,
        reason=reason,
    )


# ── power state ──────────────────────────────────────────────────────────────


def vm_power_state(vmid: int) -> str:
    """running, stopped or unknown, from the pid file as Proxmox's own
    check_running does it. No socket is opened, so the poll can't get in the
    way of Proxmox's use of the QMP socket."""
    try:
        with open(f"{RUN_DIR}/{vmid}.pid", "rb") as f:
            pid = int(f.read(32).strip())
    except FileNotFoundError:
        return "stopped"
    except (OSError, ValueError):
        return "unknown"
    if pid <= 1:
        return "unknown"
    try:
        with open(f"{PROC_DIR}/{pid}/cmdline", "rb") as f:
            words = f.read(65536).split(b"\0")
    except FileNotFoundError:
        return "stopped"
    except OSError:
        return "unknown"
    wanted = str(vmid).encode()
    for flag, value in zip(words, words[1:]):
        if flag == b"-id" and value == wanted:
            return "running"
    return "stopped"


def query_qmp_status(vmid: int) -> Optional[str]:
    """QEMU's own status word (running, paused, prelaunch...), or None. One
    short exchange; events QEMU sends before the answer are skipped."""
    import socket

    path = f"{RUN_DIR}/{vmid}.qmp"
    if not os.path.exists(path):
        return None
    deadline = time.monotonic() + 3
    try:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(2)
        sock.connect(path)
        reader = sock.makefile("rb")

        def next_message() -> dict:
            while time.monotonic() < deadline:
                line = reader.readline(65536)
                if not line:
                    raise OSError("closed")
                message = json.loads(line)
                if isinstance(message, dict) and "event" not in message:
                    return message
            raise OSError("timeout")

        next_message()  # greeting
        sock.sendall(b'{"execute": "qmp_capabilities"}\n')
        next_message()
        sock.sendall(b'{"execute": "query-status"}\n')
        reply = next_message()
        sock.close()
        status = reply.get("return", {}).get("status")
        return safe_text(status, 32) if isinstance(status, str) else None
    except (OSError, ValueError, AttributeError):
        return None


def power_status(vmid: int) -> str:
    power = vm_power_state(vmid)
    if power != "running":
        return power
    return query_qmp_status(vmid) or "running"


# ── inspecting one VM ────────────────────────────────────────────────────────


def inspect_vm(vm: dict, threshold: int, parser: str) -> VmHealth:
    try:
        path = resolve_efidisk_path(vm["vmid"], vm["efidisk"])
        data = read_efidisk(path)
        variables, used = extract_variables(data, parser)
    except Unreadable as e:
        health = VmHealth(
            vmid=vm["vmid"], name=vm["name"], state="unreadable", crash_count=None,
            last_entry="unknown", timestamp="unknown", version="unknown",
            status="unreadable", reason=safe_text(e),
        )
        health.qmp_status = power_status(vm["vmid"])
        return health

    if not variables:
        return None
    health = assess_health(variables, threshold)
    health.vmid = vm["vmid"]
    health.name = vm["name"]
    health.parser = used
    health.qmp_status = power_status(vm["vmid"])
    return health


# ── state and transitions ────────────────────────────────────────────────────


def open_state_dir() -> bool:
    try:
        os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
        st = os.lstat(STATE_DIR)
    except OSError as e:
        warn(f"no state directory ({e.strerror}); alerts are off for this run")
        return False
    if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid() or st.st_mode & 0o022:
        warn(f"{STATE_DIR} isn't a directory owned by this user and closed to others; alerts are off for this run")
        return False
    return True


class StateLock:
    """One run at a time updates the state: the timer and the hookscript's
    post-stop capture can overlap."""

    def __init__(self) -> None:
        self.fd = None

    def __enter__(self) -> bool:
        try:
            self.fd = os.open(
                STATE_DIR + "/lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600
            )
        except OSError:
            return False
        for _ in range(100):
            try:
                fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return True
            except OSError:
                time.sleep(0.2)
        return False

    def __exit__(self, *exc) -> None:
        if self.fd is not None:
            os.close(self.fd)


def load_state() -> dict:
    try:
        with open(STATE_DIR + "/state.json", "rb") as f:
            state = json.loads(f.read(MAX_CONFIG))
        if isinstance(state, dict) and isinstance(state.get("vms"), dict):
            return state
    except FileNotFoundError:
        pass
    except (OSError, ValueError):
        warn("state.json is unreadable; starting from an empty state")
    return {"version": 1, "vms": {}}


def save_state(state: dict) -> None:
    final = STATE_DIR + "/state.json"
    tmp = f"{final}.tmp.{os.getpid()}"
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(json.dumps(state, separators=(",", ":")).encode())
            f.flush()
            os.fsync(f.fileno())
        os.rename(tmp, final)
        dir_fd = os.open(STATE_DIR, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(dir_fd)
        finally:
            os.close(dir_fd)
    except OSError as e:
        warn(f"can't save the state: {e.strerror}")
        try:
            os.unlink(tmp)
        except OSError:
            pass


SYSLOG = False


def syslog_event(level: str, message: str) -> None:
    """One line to the system log through logger, when --syslog is on."""
    if not SYSLOG:
        return
    logger = find_tool("logger")
    if logger:
        run_tool([logger, "-t", "lamboot-monitor", "-p", f"daemon.{level}", "--", safe_text(message, 400)], timeout=5)


class RefuseRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def read_auth_header(path: Optional[str]) -> Optional[str]:
    if not path:
        return None
    try:
        st = os.stat(path)
        if not stat.S_ISREG(st.st_mode) or st.st_uid not in (0, os.geteuid()) or st.st_mode & 0o077:
            warn(f"{path} must be a file owned by root with mode 0600 or tighter; sending the alert without it")
            return None
        with open(path, "rb") as f:
            line = f.read(4096).decode("utf-8", "replace").strip().split("\n")[0]
        return line if line and not CONTROL_RE.search(line) else None
    except OSError:
        return None


def send_webhook(url: str, payload: dict, auth_file: Optional[str] = None) -> bool:
    """POST the payload; True when the receiver answered 2xx. A redirect is a
    failure: following one could carry the alert to another host, or from
    https to http."""
    headers = {"Content-Type": "application/json"}
    auth = read_auth_header(auth_file)
    if auth:
        headers["Authorization"] = auth
    request = urllib.request.Request(url, data=json.dumps(payload, separators=(",", ":")).encode(), headers=headers)
    try:
        opener = urllib.request.build_opener(RefuseRedirect)
        with opener.open(request, timeout=10) as response:
            return 200 <= response.status < 300
    except (urllib.error.URLError, OSError, ValueError) as e:
        warn(f"webhook failed: {getattr(e, 'reason', e)}")
        return False


def record_transitions(results: list, state: dict, full_scan: bool, webhook: Optional[str],
                       auth_file: Optional[str]) -> None:
    """Update the state and alert on a VM entering or leaving critical.

    `notified` is the status the receiver last heard about, set only when a
    delivery succeeded: a failed POST is tried again at the next poll, and a
    delivered one is never repeated. Unknown and unreadable readings change
    nothing, so a flaky read doesn't announce a recovery."""
    vms = state["vms"]
    now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    entered, recovered = [], []
    for r in results:
        key = str(r.vmid)
        previous = vms.get(key, {})
        if previous.get("status") != r.status:
            message = f"VM {r.vmid} ({r.name}) {previous.get('status', 'new')} -> {r.status}"
            warn(message)
            syslog_event("warning" if r.status in ("critical", "unreadable") else "notice", message)
        vms[key] = {
            "status": r.status,
            "since": previous["since"] if previous.get("status") == r.status and "since" in previous else now,
            "notified": previous.get("notified"),
            "reason": r.reason,
        }
        if r.status == "critical" and previous.get("notified") != "critical":
            entered.append(r)
        elif r.status in ("healthy", "warning") and previous.get("notified") == "critical":
            recovered.append(r)
    if full_scan:
        present = {str(r.vmid) for r in results}
        for key in list(vms):
            if key not in present:
                del vms[key]

    if webhook:
        for alert, group in (("lamboot-crash-loop", entered), ("lamboot-recovered", recovered)):
            if not group:
                continue
            payload = {
                "alert": alert,
                "host": hostname(),
                "vms": [asdict(r) for r in group],
                "timestamp": now,
            }
            if send_webhook(webhook, payload, auth_file):
                for r in group:
                    vms[str(r.vmid)]["notified"] = "critical" if alert == "lamboot-crash-loop" else r.status


def firmware_version() -> Optional[str]:
    """The installed OVMF firmware package's version, or None when dpkg-query
    isn't there or knows neither package."""
    dpkg = find_tool("dpkg-query")
    if not dpkg:
        return None
    for package in ("pve-edk2-firmware-ovmf", "pve-edk2-firmware"):
        rc, out = run_tool([dpkg, "-W", "-f=${Version}", package], timeout=5)
        text = out.decode("utf-8", "replace").strip()
        if rc == 0 and text and len(text) <= 64 and not CONTROL_RE.search(text):
            return text
    return None


def record_drift(configs: list, state: dict, full_scan: bool, webhook: Optional[str],
                 auth_file: Optional[str]) -> None:
    """The events that aren't a VM's health: a VM that wasn't there, a VM that
    was OVMF and isn't, the firmware package changing version.

    Until a full scan has run, a VM not seen before is only recorded: a one-VM
    run (the hookscript's) says nothing about which other VMs exist, so it must
    not stand in for the fleet's baseline. An event is recorded as seen
    only after the receiver took it (or at once when no webhook is set), so a
    failed delivery comes back at the next poll and a delivered one doesn't."""
    now = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    seen = state.get("seen")
    if not isinstance(seen, dict):
        seen = state["seen"] = {}
        # A state without this mark already holds a fleet baseline.
        state["seen_partial"] = True
    baseline = state.get("seen_partial") is True
    added, regressed = [], []
    for c in configs:
        key = str(c["vmid"])
        previous = seen.get(key)
        entry = {"vmid": c["vmid"], "name": c["name"], "bios": c["bios"]}
        if previous is None:
            if not baseline:
                added.append(entry)
            else:
                seen[key] = {"bios": c["bios"]}
        elif previous.get("bios") == "ovmf" and c["bios"] != "ovmf":
            regressed.append(entry)
        elif c["bios"] == "ovmf":
            seen[key] = {"bios": "ovmf"}
    if full_scan:
        state.pop("seen_partial", None)
        present = {str(c["vmid"]) for c in configs}
        for key in list(seen):
            if key not in present:
                del seen[key]

    version = firmware_version()
    old_version = state.get("ovmf_version")
    changed = None
    if version is not None:
        if old_version is None:
            state["ovmf_version"] = version
        elif old_version != version:
            changed = {"old": old_version, "new": version}

    def commit_vms(group: list) -> None:
        for e in group:
            seen[str(e["vmid"])] = {"bios": e["bios"]}

    def commit_version() -> None:
        state["ovmf_version"] = version

    events = []
    if added:
        events.append(("lamboot-vm-added", {"vms": added}, lambda: commit_vms(added), "VM(s) added: " + ", ".join(str(e["vmid"]) for e in added)))
    if regressed:
        events.append(("lamboot-boot-mode-regressed", {"vms": regressed}, lambda: commit_vms(regressed), "VM(s) no longer OVMF: " + ", ".join(str(e["vmid"]) for e in regressed)))
    if changed:
        events.append(("lamboot-ovmf-changed", changed, commit_version, f"OVMF firmware package {changed['old']} -> {changed['new']}"))

    for alert, payload, commit, text in events:
        warn(text)
        syslog_event("warning", text)
        if not webhook:
            commit()
            continue
        body = {"alert": alert, "host": hostname(), **payload, "timestamp": now}
        if send_webhook(webhook, body, auth_file):
            commit()


# ── fleet.toml ───────────────────────────────────────────────────────────────


def load_fleet_config(path: str = FLEET_TOML_PATH) -> dict:
    """The [monitor] section of fleet.toml, or {} when the file is absent,
    unparsable or of another schema."""
    if not os.path.exists(path):
        return {}

    toml_loader = None
    try:
        import tomllib as toml_loader  # type: ignore[import-not-found,no-redef]
    except ImportError:
        try:
            import tomli as toml_loader  # type: ignore[import-not-found,no-redef]
        except ImportError:
            warn(f"{path} present but neither tomllib nor tomli is installed; ignoring. Install python3-tomli on older distros.")
            return {}

    try:
        with open(path, "rb") as f:
            data = toml_loader.load(f)
    except Exception as e:  # TOMLDecodeError, or the OS refusing the read
        warn(f"failed to parse {path}: {e}; ignoring.")
        return {}

    schema = data.get("schema_version")
    if schema not in (None, 1):
        warn(f"{path} schema_version={schema} is not 1; ignoring it (update lamboot-tools, or write the file for schema version 1).")
        return {}

    monitor = data.get("monitor", {})
    return monitor if isinstance(monitor, dict) else {}


# ── output ───────────────────────────────────────────────────────────────────


def append_log_line(path: str, line: str) -> None:
    parent = os.path.dirname(path) or "/"
    try:
        pst = os.stat(parent)
        if not os.path.isabs(path) or pst.st_uid not in (0, os.geteuid()) or pst.st_mode & 0o022:
            warn(f"not writing {path}: its directory must be owned by root and closed to others")
            return
        fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o640)
        with os.fdopen(fd, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError as e:
        warn(f"can't write {path}: {e.strerror}")


STATUS_MARKERS = {"healthy": "OK", "warning": "WARN", "critical": "CRIT", "unknown": "UNKN", "unreadable": "UNRD"}
STATUS_ORDER = ("healthy", "warning", "critical", "unknown", "unreadable")

# --exit-code: a warning or a reading nobody could judge is 1; a crash loop or a
# volume that couldn't be read is 2. Usage errors also exit 2, with nothing on
# stdout, so a caller tells them apart by the output.
EXIT_BY_STATUS = {"healthy": 0, "warning": 1, "unknown": 1, "critical": 2, "unreadable": 2}


def exit_code_for(results: list) -> int:
    return max((EXIT_BY_STATUS[r.status] for r in results), default=0)


def render_table(results: list) -> str:
    if not results:
        return "No VMs with LamBoot detected.\n"
    lines = [f"{'VMID':>6}  {'Status':>8}  {'State':>10}  {'Crashes':>7}  {'Name'}", "-" * 60]
    for r in results:
        crashes = "-" if r.crash_count is None else r.crash_count
        vm = "file" if r.vmid == 0 else r.vmid
        lines.append(f"{vm:>6}  {STATUS_MARKERS[r.status]:>8}  {r.state:>10}  {crashes:>7}  {r.name}")
        if r.reason and r.status in ("unknown", "unreadable"):
            lines.append(f"{'':>6}  {r.reason}")
    return "\n".join(lines) + "\n"


def render_json(results: list, vars_file: Optional[str] = None) -> str:
    records = [asdict(r) for r in results]
    if vars_file:
        for record in records:
            record["vars_file"] = vars_file
    return json.dumps(records, separators=(",", ":"))


def prom_escape(value: object) -> str:
    return str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n")


def render_prometheus(results: list, now: Optional[float] = None) -> str:
    """The text exposition format (0.0.4) that node_exporter's textfile
    collector reads. A series is left out when the monitor doesn't know the
    value (no counter for an unreadable volume), never written as 0."""
    out = []

    def family(name: str, kind: str, help_text: str, samples: list) -> None:
        out.append(f"# HELP {name} {help_text}")
        out.append(f"# TYPE {name} {kind}")
        for labels, value in samples:
            if labels:
                inner = ",".join(f'{k}="{prom_escape(v)}"' for k, v in labels)
                out.append(f"{name}{{{inner}}} {value}")
            else:
                out.append(f"{name} {value}")

    def per_vm(getter) -> list:
        samples = []
        for r in results:
            value = getter(r)
            if value is not None:
                samples.append(([("vmid", r.vmid), ("name", r.name)], int(value)))
        return samples

    family("lamboot_vm_health", "gauge",
           "LamBoot boot health of the VM: 0 healthy, 1 warning, 2 critical, 3 unknown, 4 unreadable.",
           per_vm(lambda r: STATUS_ORDER.index(r.status)))
    family("lamboot_vm_state", "gauge",
           "LamBootState in the VM's NVRAM: 0 fresh, 1 booting, 2 booted OK, 3 crash loop.",
           per_vm(lambda r: r.state_code))
    family("lamboot_vm_crash_count", "gauge", "LamBootCrashCount in the VM's NVRAM.",
           per_vm(lambda r: r.crash_count))
    family("lamboot_vm_success_seen", "gauge",
           "1 when the guest has reported a good boot at least once (LamBootSuccessSeen).",
           per_vm(lambda r: None if r.success_seen is None else int(r.success_seen)))
    family("lamboot_vms", "gauge", "VMs by LamBoot boot health status.",
           [([("status", st)], sum(1 for r in results if r.status == st)) for st in STATUS_ORDER])
    stamp = int(time.time() if now is None else now)
    family("lamboot_monitor_last_run_timestamp_seconds", "gauge",
           "Unix time of the monitor's last poll.", [([], stamp)])
    return "\n".join(out) + "\n"


def write_atomic(path: str, text: str) -> None:
    """Replace PATH with TEXT in one rename, mode 0644 so the collector's user
    can read it whatever the umask is."""
    parent = os.path.dirname(path) or "."
    tmp = f"{path}.tmp.{os.getpid()}"
    try:
        pst = os.stat(parent)
        if pst.st_uid not in (0, os.geteuid()) or pst.st_mode & 0o022:
            warn(f"not writing {path}: its directory must be owned by root and closed to others")
            return
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
        try:
            os.fchmod(fd, 0o644)
            with os.fdopen(fd, "wb") as f:
                f.write(text.encode("utf-8"))
                f.flush()
                os.fsync(f.fileno())
        except BaseException:
            os.unlink(tmp)
            raise
        os.replace(tmp, path)
    except OSError as e:
        warn(f"can't write {path}: {e.strerror}")


def inspect_vars_file(path: str, threshold: int, parser: str) -> VmHealth:
    name = safe_text(os.path.basename(path), 64) or "file"
    try:
        data = read_efidisk(path)
        variables, used = extract_variables(data, parser)
    except Unreadable as e:
        return VmHealth(
            vmid=0, name=name, state="unreadable", crash_count=None, last_entry="unknown",
            timestamp="unknown", version="unknown", status="unreadable", reason=safe_text(e),
            qmp_status="none",
        )
    if not variables:
        return VmHealth(
            vmid=0, name=name, state="unknown", crash_count=None, last_entry="unknown",
            timestamp="unknown", version="unknown", status="unknown",
            reason="the store holds no LamBoot variables", parser=used, qmp_status="none",
        )
    health = assess_health(variables, threshold)
    health.name = name
    health.parser = used
    health.qmp_status = "none"
    return health


def publish(results: list, args: argparse.Namespace, fmt: str) -> None:
    if fmt == "prom":
        text = render_prometheus(results)
    elif fmt == "json":
        text = render_json(results, args.vars_file) + "\n"
    else:
        text = render_table(results)
    if args.output:
        write_atomic(args.output, text)
    else:
        sys.stdout.write(text)
        sys.stdout.flush()
    if args.log_path:
        append_log_line(args.log_path, render_json(results, args.vars_file))


def poll_once(args: argparse.Namespace, threshold: int, fmt: str, state_ok: bool) -> list:
    if args.vars_file:
        results = [inspect_vars_file(args.vars_file, threshold, args.parser)]
        publish(results, args, fmt)
        return results

    configs = scan_configs(args.vmid)
    results = []
    for vm in find_ovmf_vms(configs):
        health = inspect_vm(vm, threshold, args.parser)
        if health is not None:
            results.append(health)
    publish(results, args, fmt)

    if state_ok:
        with StateLock() as locked:
            if locked:
                state = load_state()
                full_scan = args.vmid is None
                record_transitions(results, state, full_scan, args.alert_webhook, args.alert_auth_file)
                record_drift(configs, state, full_scan, args.alert_webhook, args.alert_auth_file)
                save_state(state)
            else:
                warn("another run holds the state lock; alerts are off for this run")
    return results


STOP = threading.Event()


def wait_between_polls(cycle: int, interval: int) -> bool:
    """True when another poll should run. A test run (unprivileged, with a test
    root) replaces the pause with an executable, so no test waits for time."""
    hook = os.environ.get("LAMBOOT_MONITOR_TEST_BETWEEN", "") if ROOT else ""
    if hook:
        try:
            rc = subprocess.run([hook, str(cycle)], stdin=subprocess.DEVNULL, check=False).returncode
        except OSError:
            return False
        return rc == 0 and not STOP.is_set()
    return not STOP.wait(interval)


# ── help registry ────────────────────────────────────────────────────────────
#
# The same registry contract the lamboot-tools shell tools implement
# (summary, syntax, arguments, examples, notes, markers, see-also, maturity),
# written here because this file is one script with no library beside it.
# `--help` and `help` list the modes, `help MODE` shows one, `--dump-registry`
# prints them as JSON and `--dump-registry=records` as the line format
# scripts/registry-to-man reads. The monitor has no subcommand words: a mode is
# chosen by its flag, and the registry names each mode so it can be looked up.

MONITOR_VERSION = "0.18.0"
TOOL_NAME = "lamboot-pve-monitor"
DOC_URL = "https://lamco.ai/products/lamboot-tools/tools/lamboot-pve-monitor/"

MODES = [
    {
        "name": "check",
        "category": "Modes",
        "summary": "Read every LamBoot VM's boot health once and print or publish it",
        "syntax": "lamboot-pve-monitor [--vmid VMID | --all] [--json | --format table|json|prom] [--output FILE] [--threshold N] [--exit-code] [--webhook URL] [--alert-auth-file FILE] [--log-path FILE] [--syslog] [--parser auto|virt-fw-vars|builtin] [--fleet-config FILE]",
        "args": [
            ("--vmid VMID", "Check this VM only"),
            ("--all", "Check every VM (the default; --vmid narrows)"),
            ("--json", "Print one line of JSON (the same as --format json)"),
            ("--format FORMAT", "table (the default), json, or prom for Prometheus text for node_exporter's textfile collector"),
            ("--output FILE", "Write the output to FILE, replaced in one rename, instead of standard output"),
            ("--threshold N", "Crash counter at which a VM is critical (1 to 255; default: crash_threshold in fleet.toml, else 3)"),
            ("--exit-code", "Exit 0 when every VM is healthy, 1 on a warning or an unknown, 2 on a crash loop or an unreadable volume"),
            ("--webhook URL (or --alert-webhook URL)", "HTTPS URL told when a VM enters or leaves critical or the node drifts (default: alert_webhook in fleet.toml)"),
            ("--alert-auth-file FILE", "File holding an Authorization header value for the webhook (owned by root, mode 0600)"),
            ("--log-path FILE", "Also append the JSON line to FILE (default: log_path in fleet.toml; none)"),
            ("--syslog", "Also write transitions and drift to the system log through logger"),
            ("--parser PARSER", "How to read the variable store: auto (virt-fw-vars when installed, else built-in), virt-fw-vars or builtin"),
            ("--fleet-config FILE", "Read FILE in place of /etc/lamboot/fleet.toml"),
        ],
        "examples": [
            "sudo lamboot-pve-monitor",
            "sudo lamboot-pve-monitor --vmid 101 --json",
            "sudo lamboot-pve-monitor --json --exit-code",
            "sudo lamboot-pve-monitor --format prom --output /var/lib/prometheus/node-exporter/lamboot.prom",
        ],
        "notes": "Reads the LamBoot variables in each OVMF VM's efidisk without writing to the VM or the disk, and prints a table, one JSON line or Prometheus text. A VM is healthy, warning, critical (the crash counter reached the threshold), unknown (the guest never reported) or unreadable. With a webhook set, a VM entering or leaving critical, a new VM, a VM that went back to SeaBIOS and a firmware package change each send one message, not one per run; the state is kept in /var/lib/lamboot-monitor. Exit codes without --exit-code: 0 done, 1 not a Proxmox node or can't read the configuration, 2 a usage error. It never changes a VM's power state.",
        "offline_capable": False,
        "requires_root": True,
        "see_also": ["watch", "vars-file", "lamboot-pve-fleet", "lamboot-pve-ovmf-vars"],
        "maturity": "beta",
    },
    {
        "name": "watch",
        "category": "Modes",
        "summary": "Poll in a loop and alert on changes only",
        "syntax": "lamboot-pve-monitor --watch [SECONDS] [--json | --format table|json|prom] [--threshold N] [--webhook URL] [--alert-auth-file FILE] [--log-path FILE] [--syslog] [--parser auto|virt-fw-vars|builtin]",
        "args": [
            ("--watch [SECONDS]", "Poll every SECONDS (1 to 86400; default 60) until SIGTERM or SIGINT"),
            ("--webhook URL", "HTTPS URL told on each change"),
            ("--log-path FILE", "Append one JSON line per poll to FILE"),
            ("--syslog", "Also write transitions and drift to the system log"),
        ],
        "examples": [
            "sudo lamboot-pve-monitor --watch 60 --json --webhook https://hooks.example/lamboot",
            "sudo lamboot-pve-monitor --watch --log-path /var/log/lamboot/fleet.jsonl",
        ],
        "notes": "The loop the lamboot-pve-monitor.service unit runs. Each poll does what check does and alerts on a transition only, so a VM that stays critical sends one message. --exit-code is for one-shot runs and --watch refuses it. A failed webhook delivery is retried once. Use the unit or the lamboot-monitor.timer, not both: they share the state file under a lock, so running both costs a poll and never sends an alert twice. It never changes a VM's power state.",
        "offline_capable": False,
        "requires_root": True,
        "see_also": ["check"],
        "maturity": "experimental",
    },
    {
        "name": "vars-file",
        "category": "Modes",
        "summary": "Decode the LamBoot variables of one VARS file instead of reading VMs",
        "syntax": "lamboot-pve-monitor --vars-file FILE [--json | --format table|json|prom] [--threshold N] [--exit-code] [--parser auto|virt-fw-vars|builtin]",
        "args": [
            ("--vars-file FILE", "An OVMF VARS file or an efidisk volume to read (it is only read)"),
        ],
        "examples": [
            "lamboot-pve-monitor --vars-file /var/lib/vz/images/101/vm-101-disk-0.raw --json",
            "lamboot-pve-monitor --vars-file ./OVMF_VARS_lamboot.fd --json --exit-code",
        ],
        "notes": "Reads one file. The record has vmid 0 and the file's path in vars_file. It can't be combined with --watch, --vmid or --all, sends no alerts and keeps no state.",
        "offline_capable": True,
        "requires_root": False,
        "see_also": ["check", "lamboot-pve-ovmf-vars"],
        "maturity": "experimental",
    },
]

REGISTRY_FS = "\x1f"


def toolkit_version() -> str:
    """The lamboot-tools version, when a toolkit library is installed beside this tool."""
    env = os.environ.get("LAMBOOT_TOOLKIT_VERSION", "")
    if env:
        return env
    dirs = [os.environ.get("LAMBOOT_LIB_DIR", ""), "/usr/lib/lamboot-tools", "/usr/local/lib/lamboot-tools"]
    for d in dirs:
        if not d:
            continue
        try:
            with open(os.path.join(d, "lamboot-toolkit-lib.sh"), encoding="utf-8") as f:
                for line in f:
                    m = re.match(r'^(?:readonly )?LAMBOOT_TOOLKIT_VERSION="([^"]*)"', line)
                    if m:
                        return m.group(1)
        except OSError:
            continue
    return "unknown"


def version_line() -> str:
    tk = toolkit_version()
    return f"{TOOL_NAME} {MONITOR_VERSION}" + (f" (lamboot-tools {tk})" if tk != "unknown" else "")


def _mode_record(m: dict) -> str:
    return REGISTRY_FS.join((
        m["name"], "", m["category"], m["summary"], m["syntax"],
        "|".join(f"{n}:{d}".replace("|", "/") for n, d in m["args"]),
        "||".join(m["examples"]), m["notes"], "true" if m["offline_capable"] else "false",
        "true" if m["requires_root"] else "false", ",".join(m["see_also"]), DOC_URL, m["maturity"],
    ))


def dump_registry(kind: str) -> str:
    if kind == "records":
        return "\n".join([
            f"TOOL_NAME={TOOL_NAME}", f"TOOL_VERSION={MONITOR_VERSION}",
            f"TOOLKIT_VERSION={toolkit_version()}", "---REGISTRY-BEGIN---",
            "\n".join(_mode_record(m) for m in MODES), "---REGISTRY-END---",
        ]) + "\n"
    doc = {
        "schema_version": "v1", "tool": TOOL_NAME, "version": MONITOR_VERSION,
        "toolkit_version": toolkit_version(),
        "subcommands": [
            {
                "name": m["name"], "aliases": [], "category": m["category"], "summary": m["summary"],
                "syntax": m["syntax"],
                "args": [{"name": n, "description": d} for n, d in m["args"]],
                "examples": list(m["examples"]), "notes": m["notes"],
                "offline_capable": m["offline_capable"], "requires_root": m["requires_root"],
                "see_also": list(m["see_also"]), "doc_url": DOC_URL, "maturity": m["maturity"],
            }
            for m in MODES
        ],
    }
    return json.dumps(doc, separators=(",", ":"), ensure_ascii=False) + "\n"


def print_listing(out) -> None:
    out.write(f"{TOOL_NAME}: subcommand reference\n\n")
    out.write("Modes (chosen by their flag; the tool has no subcommand words):\n")
    for m in MODES:
        tags = (" [root]" if m["requires_root"] else "") + (f" [{m['maturity']}]" if m["maturity"] != "stable" else "")
        out.write(f"  {m['name']:<28} {m['summary']}{tags}\n")
    out.write("\nFlags (what each mode takes: help MODE):\n")
    seen = set()
    for m in MODES:
        for flag, desc in m["args"]:
            key = flag.split()[0]
            if key not in seen:
                seen.add(key)
                out.write(f"  {flag:<24} {desc}\n")
    out.write("  --help, -h               Show this list\n")
    out.write("  --version                Print the tool and toolkit version\n")
    out.write("  --dump-registry[=records]  Print this registry as JSON (or the line format)\n")
    out.write("\nExit codes:\n")
    out.write("  0 done   1 not a Proxmox node or can't read its configuration   2 a usage error\n")
    out.write("  With --exit-code: 0 healthy, 1 warning or unknown, 2 critical or unreadable\n")


def print_detail(name: str, out) -> int:
    mode = next((m for m in MODES if m["name"] == name), None)
    if mode is None:
        sys.stderr.write(f"error: unknown subcommand: {safe_text(name)}\ntry: {TOOL_NAME} help\n")
        return 1
    out.write(f"{TOOL_NAME} {mode['name']}\nCategory: {mode['category']}\nMaturity: {mode['maturity']}\n\n")
    out.write(f"  {mode['summary']}\n\nSYNTAX:\n  {mode['syntax']}\n\nARGUMENTS:\n")
    width = max(len(n) for n, _ in mode["args"])
    for n, d in mode["args"]:
        out.write(f"  {n:<{width}}  {d}\n")
    out.write("\nEXAMPLES:\n")
    for ex in mode["examples"]:
        out.write(f"  {ex}\n")
    out.write("\nNOTES:\n")
    for line in textwrap.wrap(mode["notes"], 76):
        out.write(f"  {line}\n")
    out.write("\nOFFLINE:\n  " + ("Yes: reads a file, not a VM" if mode["offline_capable"] else "No: requires an online node") + "\n")
    out.write("\nPRIVILEGE:\n  " + ("Requires root (sudo)" if mode["requires_root"] else "Runs unprivileged") + "\n")
    out.write(f"\nSEE ALSO:\n  {', '.join(mode['see_also'])}\n\nDOCUMENTATION:\n  {DOC_URL}\n")
    return 0



def usage_error(message: str) -> None:
    print(f"ERROR: {message}", file=sys.stderr)
    sys.exit(2)


def build_parser(fleet_monitor: dict) -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog=TOOL_NAME, description="LamBoot Proxmox boot health monitor", add_help=False)
    parser.add_argument("--help", "-h", action="store_true", dest="show_help", help="Show the list of modes and flags")
    parser.add_argument("--version", action="store_true", help="Print the tool and toolkit version")
    parser.add_argument(
        "--dump-registry", nargs="?", const="json", choices=("json", "records"), default=None,
        help="Print the help registry as JSON, or as the line format with =records",
    )
    parser.add_argument("--json", action="store_true", help="Output one line of JSON (the same as --format json)")
    parser.add_argument(
        "--format", choices=("table", "json", "prom"), default=None,
        help="table (default), json, or prom: Prometheus text for node_exporter's textfile collector",
    )
    parser.add_argument("--output", help="Write the output to this file, replaced in one rename, instead of stdout")
    parser.add_argument(
        "--threshold", type=int, default=None,
        help=f"Crash counter at which a VM is critical (default: [monitor].crash_threshold in fleet.toml, else {DEFAULT_THRESHOLD})",
    )
    parser.add_argument(
        "--alert-webhook", "--webhook", dest="alert_webhook", default=fleet_monitor.get("alert_webhook") or None,
        help=f"HTTPS URL notified when a VM enters or leaves critical, or the node drifts (default: [monitor].alert_webhook in {FLEET_TOML_PATH})",
    )
    parser.add_argument(
        "--alert-auth-file", default=fleet_monitor.get("alert_auth_file") or None,
        help="File holding an Authorization header value for the webhook (owned by root, mode 0600)",
    )
    parser.add_argument(
        "--log-path", default=fleet_monitor.get("log_path") or None,
        help="Also append the JSON line to this file (default: [monitor].log_path; none)",
    )
    parser.add_argument("--vmid", type=int, help="Check a specific VM only")
    parser.add_argument("--all", action="store_true", help="Check every VM (the default; --vmid narrows)")
    parser.add_argument(
        "--watch", nargs="?", const=60, default=None, type=int, metavar="SECONDS",
        help="Poll in a loop, every SECONDS (default 60), alerting on transitions only; stops on SIGTERM or SIGINT",
    )
    parser.add_argument(
        "--exit-code", action="store_true",
        help="Exit 0 when all healthy, 1 on a warning or unknown, 2 on a crash loop or an unreadable volume (one-shot runs only)",
    )
    parser.add_argument("--syslog", action="store_true", help="Also write transitions and drift to the system log through logger")
    parser.add_argument("--vars-file", metavar="FILE", help="Decode the LamBoot variables of a VARS file instead of reading VMs")
    parser.add_argument("--fleet-config", help="Override fleet.toml path for debugging")
    parser.add_argument(
        "--parser", choices=("auto", "virt-fw-vars", "builtin"), default="auto",
        help="How to read the variable store (auto: virt-fw-vars when installed, else built-in)",
    )
    return parser


def main() -> None:
    global SYSLOG
    argv = sys.argv[1:]
    # The help forms come first and read nothing: a broken fleet.toml or a
    # node that isn't Proxmox must not hide them.
    if argv[:1] == ["help"]:
        if len(argv) > 2:
            usage_error("help takes one mode name")
        if len(argv) == 2:
            sys.exit(print_detail(argv[1], sys.stdout))
        print_listing(sys.stdout)
        return
    early = build_parser({}).parse_known_args(argv)[0]
    if early.show_help:
        print_listing(sys.stdout)
        return
    if early.version:
        print(version_line())
        return
    if early.dump_registry:
        sys.stdout.write(dump_registry(early.dump_registry))
        return

    fleet_monitor = load_fleet_config()
    parser = build_parser(fleet_monitor)
    args = parser.parse_args()

    if args.fleet_config:
        override = load_fleet_config(args.fleet_config)
        if args.alert_webhook is None:
            args.alert_webhook = override.get("alert_webhook")
        if args.threshold is None:
            fleet_monitor = override or fleet_monitor

    threshold = args.threshold
    if threshold is None:
        threshold = fleet_monitor.get("crash_threshold", DEFAULT_THRESHOLD)
    if not isinstance(threshold, int) or isinstance(threshold, bool) or not 1 <= threshold <= 255:
        usage_error("the crash threshold must be an integer from 1 to 255")

    if args.alert_webhook and not str(args.alert_webhook).startswith("https://"):
        usage_error(f"alert webhook must use HTTPS: {safe_text(args.alert_webhook)}")

    if args.json and args.format not in (None, "json"):
        usage_error("--json and --format name two different formats")
    fmt = args.format or ("json" if args.json else "table")
    if args.all and args.vmid is not None:
        usage_error("--all and --vmid contradict each other")
    if args.watch is not None:
        if not 1 <= args.watch <= 86400:
            usage_error("--watch takes a number of seconds from 1 to 86400")
        if args.exit_code:
            usage_error("--exit-code is for one-shot runs; --watch reports through the log and the webhook")
    if args.vars_file and (args.watch is not None or args.vmid is not None or args.all):
        usage_error("--vars-file reads one file; it can't be combined with --watch, --vmid or --all")

    SYSLOG = args.syslog
    state_ok = False if args.vars_file else open_state_dir()

    if args.watch is None:
        results = poll_once(args, threshold, fmt, state_ok)
        if args.exit_code:
            sys.exit(exit_code_for(results))
        return

    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: STOP.set())
    cycle = 0
    while not STOP.is_set():
        cycle += 1
        poll_once(args, threshold, fmt, state_ok)
        if not wait_between_polls(cycle, args.watch):
            break


if __name__ == "__main__":
    main()

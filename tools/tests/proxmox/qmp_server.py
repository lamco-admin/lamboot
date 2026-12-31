#!/usr/bin/python3 -I
"""A QMP socket stub: QEMU's greeting and event lines first, as the real one sends them.

    qmp_server.py SOCKET STATUS [MODE]

MODE `events` (default): an event before the greeting, one before each reply.
MODE `close`: accept and hang up. MODE `silent`: accept and say nothing.
Stops after serving 20 connections or when the socket file is removed, and also,
so that it can never outlive the test that started it, when the process that
started it is gone or after LAMBOOT_TEST_HELPER_MAX_SECONDS (default 120).
"""
import ctypes
import json
import os
import signal
import socket
import sys
import time

PARENT = os.getppid()
DEADLINE = time.monotonic() + float(os.environ.get("LAMBOOT_TEST_HELPER_MAX_SECONDS", "120"))
# PR_SET_PDEATHSIG; the check after it covers a parent that died before the call.
try:
    ctypes.CDLL(None).prctl(1, signal.SIGKILL)
except (OSError, AttributeError):
    pass
if os.getppid() != PARENT:
    sys.exit(0)

path, status = sys.argv[1], sys.argv[2]
mode = sys.argv[3] if len(sys.argv) > 3 else "events"
sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
sock.bind(path)
sock.listen(4)
sock.settimeout(0.2)
event = json.dumps({"event": "RTC_CHANGE", "data": {"offset": 0}, "timestamp": {"seconds": 1, "microseconds": 0}}) + "\n"
open(path + ".ready", "w").close()
for _ in range(20 * 50):
    if not os.path.exists(path) or os.getppid() != PARENT or time.monotonic() > DEADLINE:
        break
    try:
        conn, _ = sock.accept()
    except socket.timeout:
        continue
    if mode == "close":
        conn.close()
        continue
    if mode == "silent":
        time.sleep(5)
        conn.close()
        continue
    f = conn.makefile("rwb")
    f.write(event.encode())
    f.write(b'{"QMP": {"version": {"qemu": {"major": 9}}, "capabilities": []}}\n')
    f.flush()
    for line in f:
        cmd = json.loads(line).get("execute")
        f.write(event.encode())
        if cmd == "query-status":
            f.write((json.dumps({"return": {"status": status, "running": status == "running"}}) + "\n").encode())
        else:
            f.write(b'{"return": {}}\n')
        f.flush()
    conn.close()

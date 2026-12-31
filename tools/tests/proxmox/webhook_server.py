#!/usr/bin/python3 -I
"""A throwaway HTTPS receiver for the monitor's tests.

    webhook_server.py CERT KEY DIR

Writes its port to DIR/port, appends every POST body (one line) and its
Authorization header to DIR/received, and answers with the status in DIR/mode
(default 200; 302 redirects to http://127.0.0.1:1/ to prove a redirect isn't
followed). Writes its process id to DIR/pid.

Stops when DIR/stop appears, and also, so that it can never outlive the test
that started it, when DIR is removed (the test run's scratch directory is
deleted at the end), when the process that started it is gone, or after
LAMBOOT_TEST_HELPER_MAX_SECONDS (default 120).
"""
import ctypes
import http.server
import os
import signal
import ssl
import sys
import threading
import time

cert, key, directory = sys.argv[1:4]

PARENT = os.getppid()
DEADLINE = time.monotonic() + float(os.environ.get("LAMBOOT_TEST_HELPER_MAX_SECONDS", "120"))


def die_with_parent():
    # PR_SET_PDEATHSIG; the check after it covers a parent that died before the call.
    try:
        ctypes.CDLL(None).prctl(1, signal.SIGKILL)
    except (OSError, AttributeError):
        pass
    if os.getppid() != PARENT:
        os._exit(0)


die_with_parent()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode("utf-8", "replace")
        with open(os.path.join(directory, "received"), "a") as f:
            f.write(body.replace("\n", " ") + "\n")
            f.write("AUTH " + (self.headers.get("Authorization") or "-") + "\n")
        try:
            mode = open(os.path.join(directory, "mode")).read().strip() or "200"
        except OSError:
            mode = "200"
        self.send_response(int(mode))
        if mode == "302":
            self.send_header("Location", "http://127.0.0.1:1/")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(cert, key)
server.socket = context.wrap_socket(server.socket, server_side=True)
with open(os.path.join(directory, "pid"), "w") as f:
    f.write(str(os.getpid()))
with open(os.path.join(directory, "port"), "w") as f:
    f.write(str(server.server_address[1]))


def watch_stop():
    while True:
        if (os.path.exists(os.path.join(directory, "stop"))
                or not os.path.isdir(directory)
                or os.getppid() != PARENT
                or time.monotonic() > DEADLINE):
            break
        time.sleep(0.1)
    server.shutdown()


threading.Thread(target=watch_stop, daemon=True).start()
server.serve_forever()

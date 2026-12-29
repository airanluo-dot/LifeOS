#!/usr/bin/env python3
"""Synthetic cross-process faults. The local HTTP sink never returns model output."""
from __future__ import annotations

from contextlib import contextmanager
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import queue
import signal
import subprocess
import sys
import tempfile
import threading
from uuid import UUID

from test_control import ref, require


def cli(*args, deny=None):
    child = subprocess.run([EXE, *map(str, args)], env=ENV, stdin=subprocess.DEVNULL,
                           capture_output=True, timeout=90)
    if deny:
        require(child.returncode > 0 and deny.encode() in child.stderr,
                f"{args[1]} did not refuse with {deny}: {child.stderr[-150:]!r}")
        return
    require(child.returncode == 0, f"{args[1]} returned {child.returncode}: {child.stderr[-150:]!r}")
    return json.loads(child.stdout)


def control(*args, **kw):
    return cli("control", *args, **kw)


def copy_checks(root):
    sample = control("sample", root / "Original")
    source = root / "Original/LifeOS.sqlite"
    flow = ref(sample["value"]["workflow"])
    pins = [ref(row) for row in sample["value"]["inputs"]]
    timer = control("schedule", "create", source, flow, "Clock", "once", 1, *pins)
    network = control("schedule", "create", source, flow, "Network", "network", *pins)
    cli("export", source, root / "Archive")
    a, b = root / "A.sqlite", root / "B.sqlite"
    for db in (a, b):
        require(cli("restore", root / "Archive", db)["issueCount"] == 0, "restored copy")
    # Identity and flags deliberately coincide. No source text is changed.
    first, other = [control("preview", path, sample["ref"]) for path in (a, b)]
    require(first["preview"] == other["preview"] and first["preview"]["recovered"], "expected twin previews")
    require(first["sha256"] != other["sha256"], "run decision must be copy-specific")
    grant, = first["preview"]["requiredTools"]
    access = ["--read", "--write", "--tool", grant, "--recovered"]
    control("run", b, sample["ref"], "--review", first["sha256"], *access, deny="stalePreview")
    require(control("show", b, sample["ref"])["value"]["attempt"] == 0, "wrong-copy run modified")
    x, y = [control("schedule", "review", path, timer["ref"]) for path in (a, b)]
    require(x["preview"] == y["preview"] and x["sha256"] != y["sha256"], "local schedule decision must be copy-specific")
    auto = ["schedule", "auto", b, timer["ref"], "45", "1", "--review"]
    control(*auto, x["sha256"], *access, deny="approvalRequired")
    gate = control(*auto, y["sha256"], *access)
    require(gate["value"]["state"] == "awaitingApproval" and gate["value"]["attempt"] == 1,
            "timed execution must stop at a human gate")
    require(ref(gate["value"]["schedule"]) == timer["ref"], "timer did not retain its exact revision")
    control("request", b, flow, "--id", gate["value"]["id"], *pins, deny="duplicate")
    require(not control("show", b, timer["value"]["id"])["value"]["enabled"], "once-only consumption")
    require(control("show", a, timer["value"]["id"])["value"]["enabled"], "other file mutated")
    control("cancel", b, gate["ref"], "--confirm")
    require(control("schedule", "tick", b, network["ref"]) is None, "event without network")
    pending = control("schedule", "tick", b, network["ref"], "--network-restored")
    require(pending["value"]["state"] == "awaitingApproval" and not pending["value"]["outputs"], "event auto-authorized")
    current = control("show", b, network["value"]["id"])
    require(control("schedule", "tick", b, current["ref"], "--network-restored") is None, "unconsumed trigger duplicated")
    require(len(control("list", b, "runs")) == 3 and len(control("list", a, "runs")) == 1, "schedule count")
    for db in (a, b):
        require(cli("check", db)["issueCount"] == 0, "copy integrity")
    return {"restoredCopies": 2, "crossCopyRejections": 2, "timedRuns": 1, "networkTriggers": 1}


@contextmanager
def capture_requests():
    incoming = queue.Queue()
    release = threading.Event()

    class Sink(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            self.connection.settimeout(30)
            length = int(self.headers["Content-Length"])
            require(self.path == "/v1/chat/completions" and 0 < length < 65536, "unexpected request")
            data = self.rfile.read(length)
            require(len(data) == length and json.loads(data)["model"] == "capture-only", "unexpected model identifier")
            require(self.headers.get("Authorization") is None, "credential on a synthetic request")
            operation = str(UUID(self.headers["Idempotency-Key"])).upper()
            incoming.put((operation, sha256(data).hexdigest()))
            release.wait(timeout=90)
            self.close_connection = True

    with ThreadingHTTPServer(("127.0.0.1", 0), Sink) as server:
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield f"http://127.0.0.1:{server.server_port}/v1", incoming
        finally:
            release.set()
            server.shutdown()
            worker.join(timeout=3)


def terminate_after_send(root):
    with capture_requests() as (endpoint, incoming):
        sample = control("sample", root / "Interrupt", "--local", "capture-only", endpoint)
        db = root / "Interrupt/LifeOS.sqlite"
        review = control("preview", db, sample["ref"])
        tool, = review["preview"]["requiredTools"]
        # The only process signaled by this script is the child created here,
        # running on a new synthetic library and our own numeric loopback sink.
        child = subprocess.Popen([EXE, "control", "run", db, sample["ref"], "--review", review["sha256"],
                                  "--read", "--write", "--tool", tool, "--loopback", endpoint], env=ENV,
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        try:
            received = dict(incoming.get(timeout=40) for _ in range(2))
            require(len(received) == 2 and child.poll() is None, "need two concurrent delivery attempts")
            child.kill()
            _, errors = child.communicate(timeout=20)
            require(child.returncode == -signal.SIGKILL and not errors, "child exit")
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=10)
        current = control("show", db, sample["value"]["id"])
        require(current["value"]["state"] == "running", "missing interrupted checkpoint")
        latest = control("recover", db, current["ref"], "--confirm")
        require(latest["value"]["state"] == "reconciling", "unknown outcome must block replay")
        unresolved = [item for item in latest["value"]["receipts"] if item["state"] == "unknown"]
        require(set(received) == {item["id"] for item in unresolved}, "wrong idempotency keys")
        require(latest["value"]["outputs"] == current["value"]["outputs"], "recovery invented output")
        for i, request in enumerate(unresolved):
            control("preview", db, latest["ref"], deny="reconciliationRequired")
            path = root / f"received-{i}.json"
            path.write_bytes(json.dumps({"received": request["id"], "sha256": received[request["id"]]}).encode())
            cmd = ["reconcile", db, latest["ref"], request["id"]]
            control(*cmd, "0" * 64, "performed", path, deny="wrongReceipt")
            latest = control(*cmd, request["fingerprint"], "performed", path)
            entry = next(r for r in latest["value"]["receipts"] if r["id"] == request["id"])
            require(entry["state"] == "confirmed" and entry["resultDigest"] == sha256(path.read_bytes()).hexdigest(),
                    "delivery receipt")
        require(latest["value"]["state"] == "cancelled" and latest["value"]["outputs"] == current["value"]["outputs"],
                "acknowledged deliveries must not produce a report")
        control("preview", db, latest["ref"], deny="blocked")
        require(incoming.empty(), "a request was replayed")
        require(cli("check", db)["issueCount"] == 0, "post-crash integrity")
    return {"httpSink": "loopback", "requestsReceived": len(received), "confirmedDeliveries": len(unresolved),
            "modelResults": 0, "duplicates": 0, "interruption": "SIGKILL"}


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("Usage: test_control_lifecycle.py /path/to/lifeos")
    EXE = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="lifeos-lifecycle-") as folder:
        ENV = {"PATH": os.defpath, "HOME": folder, "TMPDIR": folder, "LANG": "C.UTF-8",
               "NO_PROXY": "127.0.0.1", "no_proxy": "127.0.0.1"}
        root = Path(folder)
        print(json.dumps(copy_checks(root) | terminate_after_send(root), sort_keys=True))

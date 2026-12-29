#!/usr/bin/env python3
"""Run native UI tests with a private model-list fixture outside the sandboxed runner."""
import json
import os
import platform
import select
import socket
import subprocess
import sys
import threading
import time


LOOPBACK = "127.0.0.1"
PORT = "LIFEOS_DISCOVERY_PORT"
STATUS = "LIFEOS_DISCOVERY_STATUS"

# The status socket is read-only. The low bits count validated GETs. Bit 7 on
# the first GET means its peer closed the stream without receiving a response.
IDLE, HELD, CANCELLED, COMPLETE, RECEIVING, REJECTED = 0, 1, 0x81, 2, 0xFE, 0xFF


class FixtureError(RuntimeError):
    """Report only constant failure categories. Never echo headers, bodies or credentials."""


def validate_get(data, port):
    """One HTTP/1.1 message, direct to our numeric listener, without user data."""
    if len(data) > 16_384 or not data.endswith(b"\r\n\r\n") or data.count(b"\r\n\r\n") != 1:
        raise FixtureError("invalid request boundary")
    lines = data[:-4].split(b"\r\n")
    if lines[0] != b"GET /v1/models HTTP/1.1":
        raise FixtureError("unexpected request method or destination")
    markers = (b"synthetic reader", b"evidence reviewer", b"report the trial period", b"lifeos:", b"bearer ")
    lowered = data.lower()
    if any(item in lowered for item in markers):
        raise FixtureError("unexpected request data")
    headers = {}
    allowed = {b"host", b"accept", b"user-agent", b"accept-language", b"accept-encoding", b"connection",
               b"cache-control", b"pragma", b"priority", b"content-length"}
    for line in lines[1:]:
        key, colon, raw = line.partition(b":")
        key = key.lower()
        if not colon or key not in allowed or key in headers or any((n < 32 and n != 9) or n == 127 for n in raw):
            raise FixtureError("unexpected or repeated header")
        headers[key] = raw.strip(b" \t")
    if headers.get(b"host") != f"{LOOPBACK}:{port}".encode("ascii"):
        raise FixtureError("incorrect local host")
    if headers.get(b"content-length", b"0") != b"0":
        raise FixtureError("unexpected body")
    if headers.get(b"accept") != b"application/json" or headers.get(b"user-agent") != b"LifeOS/0.3":
        raise FixtureError("unexpected discovery client")


def listener():
    channel = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        channel.bind((LOOPBACK, 0))
        channel.listen(8)
        channel.settimeout(1)
        return channel
    except BaseException:
        channel.close()
        raise


class DiscoveryFixture:
    """Serialize both listeners and cancellation observation on one worker.

    The first GET receives no response. The second is permitted only after
    XCTest observed the first request AND observed that the XPC peer closed it.
    A protocol violation is sticky for the rest of the test run.
    """
    def __init__(self):
        self.stop = threading.Event()
        self.worker = threading.Thread(target=self._serve, daemon=True)
        self.peer = None
        self.received = bytearray()
        self.count = 0
        self.state = IDLE
        self.observed = set()
        self.issue = None
        self.deadline = None

    def __enter__(self):
        self.http = listener()
        try:
            self.status = listener()
        except BaseException:
            self.http.close()
            raise
        self.port = self.http.getsockname()[1]
        self.status_port = self.status.getsockname()[1]
        self.worker.start()
        return self

    def __exit__(self, *_):
        self.stop.set()
        self.worker.join(4)
        if self.worker.is_alive():
            raise FixtureError("fixture shutdown timed out")

    def verify(self):
        if self.issue:
            raise FixtureError(self.issue)
        if (self.worker.is_alive() or self.state != COMPLETE or self.count != 2 or
                not {IDLE, HELD, CANCELLED, COMPLETE}.issubset(self.observed)):
            raise FixtureError("missing discovery approval, cancellation or success checkpoint")

    def _close_peer(self):
        if self.peer is not None:
            self.peer.close()
            self.peer = None
        self.received.clear()
        self.deadline = None

    def _reject(self, issue):
        self.issue = self.issue or issue
        self.state = REJECTED
        self._close_peer()

    def _accept(self):
        peer, address = self.http.accept()
        if (address[0] != LOOPBACK or self.peer is not None or self.state not in (IDLE, CANCELLED)
                or self.state not in self.observed):
            peer.close()
            self._reject("early or extra connection")
            return
        self.peer = peer
        self.peer.settimeout(1)
        self.state = RECEIVING
        self.deadline = time.monotonic() + 8

    def _receive(self):
        try:
            block = self.peer.recv(4096)
        except ConnectionResetError:
            block = b""
        if not block:
            self._close_peer()
            if self.state == HELD and HELD in self.observed:
                self.state = CANCELLED
            elif self.state != COMPLETE:
                self._reject("connection closed before the expected checkpoint")
            return
        if self.state != RECEIVING:
            self._reject("body or pipelined request")
            return
        self.received.extend(block)
        if len(self.received) > 16_384:
            self._reject("oversized request")
            return
        if b"\r\n\r\n" not in self.received:
            return
        try:
            validate_get(bytes(self.received), self.port)
        except FixtureError as error:
            self._reject(str(error))
            return
        self.received.clear()
        self.count += 1
        if self.count == 1:
            self.state = HELD
            self.deadline = time.monotonic() + 45
            return
        body = json.dumps({"data": [{"id": "synthetic-draft"}, {"id": f"synthetic-reader-{self.port}"}]}).encode()
        response = (b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nConnection: close\r\n"
                    + f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body)
        self.peer.sendall(response)
        # Keep watching the read side until EOF. A body sent in a later
        # packet or a second request on this connection also invalidates the run.
        self.peer.shutdown(socket.SHUT_WR)
        self.state = COMPLETE
        self.deadline = None

    def _serve(self):
        try:
            while True:
                closing = self.stop.is_set()
                watched = [self.http, self.status] + ([self.peer] if self.peer is not None else [])
                ready, _, _ = select.select(watched, [], [], 0 if closing else 0.1)
                if closing and not ready:
                    break
                if self.deadline is not None and time.monotonic() >= self.deadline:
                    self._reject("discovery request timed out")
                # Drain peer events before responding to a simultaneous status
                # probe so it cannot report idle while a request is incoming.
                if self.peer in ready:
                    self._receive()
                if self.http in ready:
                    self._accept()
                if self.status in ready:
                    channel, _ = self.status.accept()
                    with channel:
                        channel.settimeout(1)
                        channel.sendall(bytes([self.state]))
                        self.observed.add(self.state)
        except OSError:
            self._reject("fixture socket error")
        finally:
            self._close_peer()
            self.http.close()
            self.status.close()


def run_ui(derived, result):
    command = ["xcodebuild", "test", "-project", "LifeOS.xcodeproj", "-scheme", "LifeOS",
               "-configuration", "Debug", "-derivedDataPath", derived,
               "-destination", "platform=macOS,arch=arm64", "-parallel-testing-enabled", "NO",
               "-only-testing:LifeOSUITests", "-skip-testing:LifeOSUITests/LocalInferenceUITests",
               "-resultBundlePath", result]
    with DiscoveryFixture() as fixture:
        env = dict(os.environ)
        for key, value in [(PORT, fixture.port), (STATUS, fixture.status_port)]:
            env.pop(key, None)
            env["TEST_RUNNER_" + key] = str(value)
        process = subprocess.run(command, env=env)
    # A skipped test, missing environment or extra connection must never be
    # mistaken for a successful discovery run just because xcodebuild exited 0.
    fixture.verify()
    if process.returncode == 0:
        print("Verified two anonymous GET /v1/models requests, in-flight cancellation and model selection.",
              flush=True)
    return process.returncode


if __name__ == "__main__":
    if sys.platform != "darwin" or platform.machine() != "arm64" or len(sys.argv) != 3:
        raise SystemExit("Run test_mac_ui.py DERIVED_DATA RESULT_BUNDLE on an isolated Apple Silicon Mac.")
    try:
        sys.exit(run_ui(*sys.argv[1:]))
    except FixtureError as error:
        raise SystemExit(f"Local discovery verification failed: {error}") from None
    except OSError:
        raise SystemExit("Could not run native tests with the local discovery fixture.") from None

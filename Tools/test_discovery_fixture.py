#!/usr/bin/env python3
"""Portable tests of the isolated discovery host. No app, model or external service is used."""
from contextlib import redirect_stdout
import http.client
import io
import json
import os
import socket
import subprocess
import time
import unittest
from unittest.mock import patch

import test_mac_ui as driver


def connect(port):
    return socket.create_connection(("127.0.0.1", port), timeout=2)


def observe(port):
    with connect(port) as probe:
        status = probe.recv(1)
        if len(status) != 1 or probe.recv(1):
            raise AssertionError("Status must be exactly one byte")
        return status[0]


def wait(port, target):
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        current = observe(port)
        if current == target:
            return
        if current == driver.REJECTED:
            raise AssertionError("Unexpected fixture failure")
        time.sleep(0.01)
    raise AssertionError("Fixture checkpoint timed out")


def request(port, extra=b""):
    return (b"GET /v1/models HTTP/1.1\r\n" + f"Host: 127.0.0.1:{port}\r\n".encode() +
            b"Accept: application/json\r\nUser-Agent: LifeOS/0.3\r\nAccept-Encoding: identity\r\n" +
            b"Accept-Language: en-US,en;q=0.9\r\nConnection: keep-alive\r\n" + extra + b"\r\n")


class DiscoveryHostTests(unittest.TestCase):
    def approved_exchange(self, port, status):
        self.assertNotEqual(port, status)
        for _ in range(3):
            self.assertEqual(observe(status), driver.IDLE)
        with connect(port) as first:
            raw = request(port)
            first.sendall(raw[:23])
            wait(status, driver.RECEIVING)
            first.sendall(raw[23:])
            wait(status, driver.HELD)
            # No HTTP reply is permitted before the XPC peer cancels.
            first.settimeout(0.08)
            with self.assertRaises(socket.timeout):
                first.recv(1)
        wait(status, driver.CANCELLED)
        with connect(port) as second:
            second.sendall(request(port, b"Content-Length: 0\r\n"))
            with http.client.HTTPResponse(second) as response:
                response.begin()
                self.assertEqual(response.status, 200)
                self.assertEqual(response.getheader("Content-Type"), "application/json")
                self.assertEqual(json.loads(response.read()), {"data": [
                    {"id": "synthetic-draft"}, {"id": f"synthetic-reader-{port}"}
                ]})
        wait(status, driver.COMPLETE)

    def test_cancel_then_approve_with_independent_status_channel(self):
        with driver.DiscoveryFixture() as fixture:
            self.assertEqual(fixture.http.getsockname(), ("127.0.0.1", fixture.port))
            self.assertEqual(fixture.status.getsockname(), ("127.0.0.1", fixture.status_port))
            self.approved_exchange(fixture.port, fixture.status_port)
        fixture.verify()
        self.assertEqual(fixture.count, 2)
        self.assertFalse(fixture.worker.is_alive())
        self.assertEqual((fixture.http.fileno(), fixture.status.fileno()), (-1, -1))

    def test_credentials_wrong_request_body_or_extra_headers_fail_closed(self):
        invalid = {
            "authorization": lambda b: b.replace(b"\r\n\r\n", b"\r\naUThoRizAtion: SYNTHETIC_VALUE\r\n\r\n"),
            "proxy key": lambda b: b.replace(b"Accept-Encoding", b"Proxy-Authorization"),
            "cookie": lambda b: b.replace(b"Accept-Language", b"Cookie"),
            "api key": lambda b: b.replace(b"Accept-Language", b"X-Api-Key"),
            "idempotency": lambda b: b.replace(b"Accept-Language", b"Idempotency-Key"),
            "private text": lambda b: b.replace(b"keep-alive", b"Synthetic Reader"),
            "method": lambda b: b.replace(b"GET ", b"POST "),
            "route": lambda b: b.replace(b"/v1/models ", b"/v1/models?x=1 "),
            "not loopback": lambda b: b.replace(b"127.0.0.1", b"models.invalid"),
            "wrong port": lambda b: b.replace(b"127.0.0.1:", b"127.0.0.1:1"),
            "second host": lambda b: b.replace(b"Accept-Language", b"Host"),
            "request body": lambda b: b + b"SYNTHETIC_VALUE",
            "pipelined": lambda b: b + b,
            "chunked": lambda b: b.replace(b"Accept-Language", b"Transfer-Encoding"),
            "nonzero length": lambda b: b[:-2] + b"Content-Length: 1\r\n\r\n",
            "duplicate length": lambda b: b[:-2] + b"Content-Length: 0\r\ncontent-length: 0\r\n\r\n",
            "excessive": lambda b: b[:-2] + b" " * 16_384,
        }
        for name, change in invalid.items():
            with self.subTest(name=name), driver.DiscoveryFixture() as fixture:
                self.assertEqual(observe(fixture.status_port), driver.IDLE)
                with connect(fixture.port) as sock:
                    sock.sendall(change(request(fixture.port)))
                    wait(fixture.status_port, driver.REJECTED)
                self.assertNotIn("SYNTHETIC_VALUE", fixture.issue)
                self.assertEqual(fixture.count, 0)
                self.assertEqual(observe(fixture.status_port), driver.REJECTED)

    def test_connection_before_initial_ui_checkpoint_is_rejected(self):
        with driver.DiscoveryFixture() as fixture:
            with connect(fixture.port) as early:
                self.assertEqual(early.recv(1), b"")
                wait(fixture.status_port, driver.REJECTED)
        with self.assertRaises(driver.FixtureError):
            fixture.verify()

    def test_delayed_body_or_concurrent_request_invalidates_held_get(self):
        for extra in (True, False):
            with self.subTest(extra=extra), driver.DiscoveryFixture() as fixture:
                self.assertEqual(observe(fixture.status_port), driver.IDLE)
                with connect(fixture.port) as first:
                    first.sendall(request(fixture.port))
                    wait(fixture.status_port, driver.HELD)
                    if extra:
                        with connect(fixture.port):
                            wait(fixture.status_port, driver.REJECTED)
                    else:
                        first.sendall(b"body after a clean header")
                        wait(fixture.status_port, driver.REJECTED)

    def test_cancellation_checkpoint_is_required_before_second_connection(self):
        with driver.DiscoveryFixture() as fixture:
            self.assertEqual(observe(fixture.status_port), driver.IDLE)
            with connect(fixture.port) as first:
                first.sendall(request(fixture.port))
                wait(fixture.status_port, driver.HELD)
            # Make the next request before observing cancellation.
            with connect(fixture.port) as early:
                self.assertEqual(early.recv(1), b"")
                wait(fixture.status_port, driver.REJECTED)

    def test_late_body_after_second_response_invalidates_success(self):
        with driver.DiscoveryFixture() as fixture:
            self.assertEqual(observe(fixture.status_port), driver.IDLE)
            with connect(fixture.port) as first:
                first.sendall(request(fixture.port))
                wait(fixture.status_port, driver.HELD)
            wait(fixture.status_port, driver.CANCELLED)
            with connect(fixture.port) as second:
                second.sendall(request(fixture.port))
                with http.client.HTTPResponse(second) as reply:
                    reply.begin()
                    self.assertEqual(reply.status, 200)
                    reply.read()
                wait(fixture.status_port, driver.COMPLETE)
                second.sendall(b"delayed body")
                wait(fixture.status_port, driver.REJECTED)
        with self.assertRaises(driver.FixtureError):
            fixture.verify()

    def test_third_connection_invalidates_completed_discovery(self):
        with driver.DiscoveryFixture() as fixture:
            self.approved_exchange(fixture.port, fixture.status_port)
            with connect(fixture.port):
                wait(fixture.status_port, driver.REJECTED)
        with self.assertRaises(driver.FixtureError):
            fixture.verify()

    def test_driver_preserves_the_native_command_and_rejects_skipped_discovery(self):
        def xcode(command, env, code=0):
            self.assertEqual(command, [
                "xcodebuild", "test", "-project", "LifeOS.xcodeproj", "-scheme", "LifeOS",
                "-configuration", "Debug", "-derivedDataPath", "SyntheticBuild",
                "-destination", "platform=macOS,arch=arm64", "-parallel-testing-enabled", "NO",
                "-only-testing:LifeOSUITests", "-skip-testing:LifeOSUITests/LocalInferenceUITests",
                "-resultBundlePath", "SyntheticResult"
            ])
            self.assertNotIn(driver.PORT, env)
            self.assertNotIn(driver.STATUS, env)
            self.approved_exchange(int(env["TEST_RUNNER_" + driver.PORT]),
                                   int(env["TEST_RUNNER_" + driver.STATUS]))
            return subprocess.CompletedProcess(command, code)

        def failed_run(command, env):
            return xcode(command, env, 65)

        with patch.dict(os.environ, {driver.PORT: "ignored", driver.STATUS: "ignored"}, clear=True):
            with patch.object(driver.subprocess, "run", side_effect=xcode), redirect_stdout(io.StringIO()):
                self.assertEqual(driver.run_ui("SyntheticBuild", "SyntheticResult"), 0)
            failed = io.StringIO()
            with patch.object(driver.subprocess, "run", side_effect=failed_run), redirect_stdout(failed):
                self.assertEqual(driver.run_ui("SyntheticBuild", "SyntheticResult"), 65)
                self.assertEqual(failed.getvalue(), "")
            with patch.object(driver.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)):
                with self.assertRaises(driver.FixtureError):
                    driver.run_ui("SyntheticBuild", "SyntheticResult")


if __name__ == "__main__":
    unittest.main()

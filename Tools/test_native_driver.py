#!/usr/bin/env python3
"""Portable, synthetic unit tests. Never start an app, access a service or save an acceptance record."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

import test_mac_model as driver


class NativeDriverTests(unittest.TestCase):
    def test_only_an_explicit_hosted_mac_can_select_a_save_location(self):
        hosted = {"CI": "true", "GITHUB_ACTIONS": "true", "RUNNER_OS": "macOS",
                  "LIFEOS_TEST_MAC_SAVE": "1", "LIFEOS_MAC_RUNNER_ENVIRONMENT": "github-hosted"}
        with patch.dict(os.environ, hosted, clear=True):
            self.assertTrue(driver.allow_file_panel())
        for missing in hosted:
            with self.subTest(missing=missing), patch.dict(os.environ, {**hosted, missing: ""}, clear=True):
                self.assertFalse(driver.allow_file_panel())
        with patch.dict(os.environ, {**hosted, "LIFEOS_MAC_RUNNER_ENVIRONMENT": "self-hosted"}, clear=True):
            self.assertFalse(driver.allow_file_panel())

    def test_limit_the_environment_to_the_correct_test_runner(self):
        for modern in (True, False):
            with self.subTest(modern=modern), tempfile.TemporaryDirectory() as directory:
                products = Path(directory)
                target = {"BlueprintName": driver.RUNNER, "EnvironmentVariables": {"KEEP": "value"}}
                host = {"BlueprintName": "OtherTests"}
                source = ({"TestConfigurations": [{"TestTargets": [host, target]}]} if modern else
                          {driver.RUNNER: target, "OtherTests": host})
                original = products / "LifeOS.xctestrun"
                raw = plistlib.dumps(source)
                original.write_bytes(raw)
                for save, expected in [(False, "preview-only"), (True, "isolated-hosted")]:
                    plan = plistlib.loads(driver.derived_descriptor(products, 15151, save))
                    change = plan["TestConfigurations"][0]["TestTargets"][1] if modern else plan[driver.RUNNER]
                    same = plan["TestConfigurations"][0]["TestTargets"][0] if modern else plan["OtherTests"]
                    self.assertEqual(same, host)
                    self.assertEqual(change["EnvironmentVariables"],
                                     {"KEEP": "value", driver.SCOPE: expected, driver.PORT: "15151"})
                    self.assertEqual(change["SystemAttachmentLifetime"], "keepNever")
                    self.assertEqual(change["UserAttachmentLifetime"], "keepAlways")
                    self.assertEqual(original.read_bytes(), raw)
                (products / "LifeOS-duplicate.xctestrun").write_bytes(raw)
                with self.assertRaises(driver.VerificationError):
                    driver.derived_descriptor(products, 15151, True)

    def test_http_success_and_prompt_processing_do_not_count_as_generation(self):
        # Synthetic parser inputs, deliberately excluding any model content.
        post = "request: POST /v1/chat/completions 127.0.0.1 200\n"
        prompt = "prompt eval time = 1ms / 21 tokens\n"
        generation = "eval time = 2ms / 12 tokens\n"
        good = (prompt + generation + post) * 3
        self.assertEqual(driver.check_inference(good), (3, [12, 12, 12]))
        for rejected in [good + post, (prompt + post) * 3, good.replace("12 tokens", "0 tokens", 1),
                         good.replace("200", "429", 1), good.replace("completions", "unsupported", 1)]:
            with self.assertRaises(driver.VerificationError):
                driver.check_inference(rejected)

    def test_only_a_single_verified_attachment_under_the_export_directory(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(driver.subprocess, "run"):
            root = Path(directory)
            folder = root / "attachments"
            folder.mkdir()
            metadata = folder / "manifest.json"
            item = {"exportedFileName": "data.json", "suggestedHumanReadableName": "LifeOS-Verified-Run.json"}
            body = json.dumps({"format": "org.lifeos.control"}).encode("utf-8")
            payload = folder / item["exportedFileName"]
            payload.write_bytes(body)
            metadata.write_text(json.dumps([{"attachments": [item]}]))
            self.assertEqual(driver.export_digest(root, root / "result"), hashlib.sha256(body).hexdigest())
            for entries in [[], [item, item], [{**item, "exportedFileName": "../data.json"}]]:
                metadata.write_text(json.dumps([{"attachments": entries}]))
                with self.assertRaises(driver.VerificationError):
                    driver.export_digest(root, root / "result")
            metadata.write_text(json.dumps([{"attachments": [item]}]))
            payload.unlink()
            payload.symlink_to(metadata)
            with self.assertRaises(driver.VerificationError):
                driver.export_digest(root, root / "result")

    def test_diagnostics_do_not_return_typed_paths_or_body(self):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "ui.log"
            log.write_text("send /synthetic/private/hidden\n"
                           "/synthetic/LocalInferenceUITests.swift:211: error: savePanel (hidden)\n"
                           "ControlExportVerifier.swift:99: error: scope (confidential)\n")
            self.assertEqual(driver.failure_context(log),
                             "ControlExportVerifier.swift:99, LocalInferenceUITests.swift:211, savePanel, scope")


if __name__ == "__main__":
    unittest.main()

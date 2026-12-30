#!/usr/bin/env python3
"""Synthetic interoperability and safety tests for the read-only control file checker."""
import contextlib
import csv
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

import verify_exchange as verifier


class ExchangeChecker(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="lifeos-control-check-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.manifest = {"format": "org.lifeos.control", "version": 1, "description": "合成资料"}
        self.body = {key: [] for key in verifier.GROUPS}
        self.body["agents"] = [{"version": 1, "name": "=1+2", "extra": [True, False, None, 123, 1e-7]}]
        self.body["workflows"] = [{"version": 1, "steps": [{"id": "synthetic", "run": False}]}]
        self.body["artifacts"] = [{"version": 1, "text": "中文，🌎\n[1]"},
                                  {"version": 1, "text": "第二项"}]
        self.json = json.dumps({**self.manifest, **self.body}, ensure_ascii=False)
        self.sample = self.write("reference.json", self.json)

    def write(self, name, content):
        target = self.root / name
        target.write_bytes(content if isinstance(content, bytes) else content.encode())
        return target

    def csv(self):
        output = io.StringIO(newline="")
        writer = csv.writer(output)
        writer.writerow(["section", "index", "field", "value"])
        for group, items in {"manifest": [self.manifest], **self.body}.items():
            for index, item in enumerate(items):
                for key, value in item.items():
                    writer.writerow([group, index, key, json.dumps(value)])
        return output.getvalue()

    def markdown(self):
        fence = chr(96) * 3
        output = "# LifeOS Agent Control Center\n"
        for key, value in {"manifest": self.manifest, **self.body}.items():
            output += f"\n## {key}\n\n{fence}json\n{json.dumps(value)}\n{fence}\n"
        return output

    def yaml(self):
        return """---
format: org.lifeos.control
version: 1
description: '合成资料'
agents:
- version: 1
  name: "=1+2"
  extra: [true, false, null, 123, 1.0e-7]
workflows:
  -
    version: 1
    steps:
      - id: synthetic
        run: false
tools: []
runs: []
artifacts:
  - version: 1
    text: "中文，🌎\\n[1]"
  - version: 1
    text: 第二项
...
"""

    def zip(self, name="control.json", method=zipfile.ZIP_DEFLATED):
        output = io.BytesIO()
        with zipfile.ZipFile(output, "w", compression=method) as archive:
            archive.writestr(name, self.json)
        return output.getvalue()

    def check_cli(self, *paths):
        output = io.StringIO()
        with patch.object(sys, "argv", ["verify_exchange", *map(str, paths)]), contextlib.redirect_stdout(output):
            status = verifier.main()
        return status, json.loads(output.getvalue())

    def test_interoperability(self):
        forms = {"file.yaml": self.yaml(), "file.csv": self.csv(), "file.md": self.markdown(),
                 "file.zip": self.zip(), "store.zip": self.zip(method=zipfile.ZIP_STORED)}
        for name, content in forms.items():
            with self.subTest(name=name):
                status, report = self.check_cli(self.write(name, content), "--compare", self.sample)
                self.assertEqual(status, 0)
                self.assertTrue(report["equivalent"])
                self.assertEqual(report["counts"]["artifacts"], 2)
                self.assertEqual(report["changed"], [])

    def test_actual_values_and_order(self):
        changed = self.json.replace("true, false", "1, 0")
        status, report = self.check_cli(self.write("types.json", changed), "--compare", self.sample)
        self.assertEqual((status, report["changed"]), (2, ["agents"]))
        self.body["artifacts"].reverse()
        status, report = self.check_cli(self.write("order.md", self.markdown()), "--compare", self.sample)
        self.assertEqual((status, report["changed"]), (2, ["artifacts"]))
        self.assertNotIn("第二项", str(report))

    def test_bad_structure(self):
        for content in [
            self.json.replace('"name"', '"n\\u0061me":0,"name"'),
            self.json.replace('"name"', '"\\u00e9":1,"e\\u0301":2,"name"'),
            self.json.replace('"version": 1', '"version": 1.0'),
            self.json.replace('"version": 1', '"version": true'),
            self.json.replace('"version": 1', '"version": 2'),
            self.json.replace('"agents"', '"members"'),
            self.json.replace('"name"', '"access_Token"'),
            self.json.replace('"name"', '"api-key"'),
            self.json.replace('"name"', '"Authorization"'),
            self.json.replace('"name"', '"api\u200dkey"'),
            self.json.replace('"name"', '"ＡＰＩ＿ＫＥＹ"'),
            self.json.replace('"name"', '"pass\u0304word"'),
            self.json.replace('"runs": []', '"runs": [{"version":1,"toolBindings":[{"version":1.0}]}]'),
            self.json.replace('"runs": []', '"runs": [{"version":1,"toolBindings":[{"version":2}]}]'),
            self.json.replace('"runs": []', '"runs": [{"version":1,"toolBindings":[{}]}]'),
            self.json.replace('"text": "第二项"', '"record": {"schema":true}'),
            self.json.replace("123", "1e999"),
            self.json.replace("123", "1e-400"),
            self.json.replace("123", "NaN"),
            self.json.replace("123", "[" * 49 + "100" + "]" * 49),
            self.json.replace("合成资料", "\\ud800"),
            self.json.replace("合成资料", "\\u0000"),
        ]:
            status, report = self.check_cli(self.write("bad.json", content))
            self.assertEqual(status, 1)
            self.assertFalse(report["valid"])
            self.assertNotIn("合成资料", str(report))

    def test_no_implicit_syntax_or_overwrites(self):
        for extension, content in [
            ("yaml", self.yaml().replace("synthetic", "*alias")),
            ("yaml", self.yaml().replace("synthetic", "!!python/object:object")),
            ("yaml", self.yaml().replace("synthetic", "&alias text")),
            ("yaml", self.yaml().replace("synthetic", "first\u2028second")),
            ("yaml", self.yaml().replace("synthetic", "first\u0085second")),
            ("yaml", self.yaml().replace("format:", "format: 1\nformat:")),
            ("yaml", self.yaml().replace("version: 1", "version: 1\n<<: {}")),
            ("md", self.markdown() + "![unsafe](example.invalid)"),
            ("md", self.markdown().replace("## tools", "## agents")),
            ("csv", self.csv() + "manifest,0,format,1\n"),
            ("csv", self.csv() + "runs,0,extra,=1+1\n"),
            ("csv", self.csv() + "manifest,0,agents,[]\n"),
            ("csv", self.csv().replace("agents,0,", "agents,4,")),
            ("csv", self.csv().replace("\r\n", "\r")),
            ("csv", self.csv() + 'agents,0,forged, "ambiguous"\n'),
        ]:
            status, _ = self.check_cli(self.write("bad." + extension, content))
            self.assertEqual(status, 1, content)

    def test_bounded_fragments_and_multiline_cells(self):
        budget = verifier.DecodeBudget(remaining=8)
        verifier.parse_json('["a", "b", 1]', budget)
        verifier.parse_json('{"k": false}', budget)
        with self.assertRaises(verifier.Invalid):
            verifier.parse_json("[1]", budget)
        multiline = self.csv() + 'manifest,0,matrix,"[1,\r\n2]"\r\n'
        self.assertEqual(self.check_cli(self.write("rows.csv", multiline))[0], 0)
        large = "q" * 8192
        text = self.yaml().replace("  extra: [true, false, null, 123, 1.0e-7]",
                                   "  extra:\n  - '" + large + "'")
        self.assertEqual(self.check_cli(self.write("quoted.yaml", text))[0], 0)
        with_mark = self.yaml().replace("  extra: [true, false, null, 123, 1.0e-7]",
                                        "  extra:\n  - \u0301start")
        item = verifier.read(self.write("combining.yaml", with_mark))
        self.assertEqual(item["agents"][0]["extra"], ["\u0301start"])

    def test_only_one_regular_member(self):
        symlink = zipfile.ZipInfo("control.json")
        symlink.external_attr = 0o120777 << 16
        damaged = bytearray(self.zip())
        damaged[44] ^= 0x2
        for data in [self.zip("../fault.txt"), self.zip(symlink), bytes(damaged),
                     self.zip() + b"hiding", self.zip()[:85], b"", b"PK\x03\x04"]:
            self.assertEqual(self.check_cli(self.write("invalid.zip", data))[0], 1)
        link = self.root / "other.json"
        link.symlink_to(self.sample)
        self.assertEqual(self.check_cli(link)[0], 1)
        oversized = self.root / "big.zip"
        with oversized.open("wb") as file:
            file.truncate(verifier.MAX_FILE + 1)
        self.assertEqual(self.check_cli(oversized)[0], 1)


if __name__ == "__main__":
    unittest.main()

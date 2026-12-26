#!/usr/bin/env python3
"""Synthetic v1 fixtures for both verification modes. Run with python3 -B Tools/test_verify.py."""
import base64
import copy
import hashlib
import json
import os
import subprocess
import sys
import tempfile
import unittest
from contextlib import ExitStack
from pathlib import Path
from uuid import UUID

if __package__:
    from . import verify
else:
    import verify

HERE = Path(__file__).resolve().parent
SAMPLE = HERE.parent / "Examples" / "Study.lifeos"


def uid(n):
    return str(UUID(int=n)).upper()


def encoded(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def payload(value):
    return base64.b64encode(encoded(value)).decode("ascii")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def reference(obj, revision, fragment=None):
    ref = {"library": uid(1000), "object": uid(obj), "revision": uid(revision)}
    if fragment is not None:
        ref["fragment"] = uid(fragment)
    return ref


def record(obj, revision, kind="note", **content):
    body = {"title": "SYNTHETIC_TITLE", "text": "SYNTHETIC_BODY", "fields": {},
            "fragments": [], "links": []}
    body.update(content)
    return {"id": uid(obj), "library": uid(1000), "kind": kind, "schema": 1, "space": "study",
            "author": "SYNTHETIC_AUTHOR", "reason": "SYNTHETIC_REQUEST",
            "revision": uid(revision), "recordedMS": 500 + revision, "content": body}


def selection_payload(items, excluded):
    return payload({"items": items, "excluded": excluded})


class Package:
    def __init__(self):
        self.original = b"SYNTHETIC_ORIGINAL\x00"
        self.blob = digest(self.original)
        anchors = [
            ("text", "计划", dict(block=uid(301), utf16=2, length=2, prefix="😀", suffix="。")),
            ("media", "SYNTHETIC_QUOTE", dict(track="audio", startMS=75000, endMS=80000)),
            ("pdf", "Page", dict(page=2, rotation=90, x=0.1, y=0.2, width=0.3, height=0.5)),
            ("web", "Snapshot", dict(url="https://example.invalid/article", capturedMS=4, snapshot=self.blob)),
            ("record", "Field", dict(container="sheet", key="stable", field="name")),
            ("node", "Node", dict(id=uid(302))),
        ]
        parts = [{"id": uid(100 + i), "anchor": {kind: positions}, "quote": quote}
                 for i, (kind, quote, positions) in enumerate(anchors)]
        items = [reference(1, 11, 100), reference(2, 12)]
        self.records = [
            record(1, 11, text="😀计划。", original=self.blob, fragments=parts,
                   fields={"PRIVATE_FIELD": "SYNTHETIC_VALUE"}, knownMS=50, validFromMS=10, validUntilMS=30),
            record(2, 12),
            record(3, 13, "selection", links=items, fields={"selection": "1"},
                   payload=selection_payload(items, [reference(1, 11, 101)])),
            record(4, 14, "relation", edge={"from": items[0], "to": items[1],
                                           "kind": "cites", "status": "unverified"}),
            dict(record(1, 15, text="revised"), previous=uid(11)),
        ]
        self.receipts = [
            {"id": uid(201), "fingerprint": digest(b"receipt-1"),
             "versions": [reference(i, i+10) for i in range(1, 5)]},
            {"id": uid(202), "fingerprint": digest(b"receipt-2"), "versions": [reference(1, 15)]},
        ]
        self.partial = False

    def write(self, folder, reformat=False):
        folder.mkdir(exist_ok=True)

        def chunks(rows):
            keys = []
            width = 1 if reformat else max(len(rows), 1)
            for start in range(0, len(rows), width):
                group = rows[start:start + width]
                raw = b"".join((json.dumps(item, sort_keys=True).encode() if reformat else encoded(item))
                               + b"\n" for item in group)
                key = digest(raw)
                (folder / (key + ".jsonl")).write_bytes(raw)
                keys.append(key)
            return keys

        (folder / (self.blob + ".bin")).write_bytes(self.original)
        manifest = {"library": uid(1000), "format": "org.lifeos.archive", "version": 1,
                    "versions": len(self.records), "records": chunks(self.records),
                    "receipts": chunks(self.receipts), "originals": {self.blob: len(self.original)},
                    "partial": self.partial}
        (folder / "manifest.json").write_bytes(encoded(manifest))
        return manifest


class VerifierTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.a, self.b = self.root / "a", self.root / "b"
        self.sample = Package()
        self.manifest = self.sample.write(self.a)

    def both(self, left, right=None):
        regular = verify.verify(left, right)
        self.assertEqual(regular, verify.verify(left, right, bounded=True))
        return regular

    def invalid(self, path):
        for bounded in (False, True):
            with self.subTest(bounded=bounded):
                with self.assertRaises((ValueError, KeyError, TypeError, AttributeError, OSError)):
                    verify.verify(path, bounded=bounded)

    def test_folder_shapes_targets_and_single_parent(self):
        self.sample.partial = True
        self.sample.records.append(record(5, 16, "folder", text="", links=[reference(1, 11)]))
        self.sample.write(self.a)
        self.assertTrue(self.both(self.a)["valid"])
        for content in [{"text": "unexpected"}, {"links": [reference(1, 11, 100)]},
                        {"title": ".."}, {"fields": {"deleted": "true"}},
                        {"links": [reference(4, 14)]}, {"links": [reference(1, 11), reference(1, 15)]}]:
            with self.subTest(content=content):
                broken = copy.deepcopy(self.sample)
                broken.records[-1]["content"].update(content)
                broken.write(self.b)
                self.invalid(self.b)
        duplicate = record(6, 17, "folder", text="", links=[reference(1, 15)])
        self.sample.records.append(duplicate)
        self.sample.write(self.b)
        self.invalid(self.b)
        # The same batch can insert a new membership before removing the original one.
        self.sample.records.append(dict(record(5, 18, "folder", text=""), previous=uid(16)))
        self.sample.write(self.a)
        self.assertTrue(self.both(self.a)["valid"])

    def test_folder_cycle_validation_is_iterative(self):
        self.sample.partial = True
        for index in range(1200):
            links = [] if index == 0 else [reference(1999 + index, 3999 + index)]
            self.sample.records.append(record(2000 + index, 4000 + index, "folder", text="", links=links))
        self.sample.write(self.a)
        self.assertTrue(self.both(self.a)["valid"])
        self.sample.records.append(dict(record(2000, 6000, "folder", text="", links=[reference(3199, 5199)]),
                                        previous=uid(4000)))
        self.sample.write(self.b)
        self.invalid(self.b)

    def test_historical_sample(self):
        result = self.both(SAMPLE, SAMPLE)
        self.assertTrue(result["equivalent"])
        self.assertEqual(result["inventory"]["versions"], 19)
        self.assertEqual(result["inventory"]["originals"], 2)
        self.assertEqual(result["differenceCount"], 0)

    def test_all_anchors_rechunked_with_reordered_receipts(self):
        self.sample.receipts.reverse()
        self.sample.write(self.b, reformat=True)
        result = self.both(self.a, self.b)
        self.assertEqual(result["inventory"], dict(objects=4, versions=5, links=4, fragments=6,
                                                     receipts=2, originals=1, bytes=len(self.sample.original)))
        self.assertTrue(result["equivalent"])

    def test_field_paths_order_direction_selection_and_privacy(self):
        c = self.sample.records[0]["content"]
        c["fields"]["PRIVATE_FIELD"] = "SENSITIVE_CHANGE"
        c["title"] = "SENSITIVE_TITLE"
        c["fragments"][1]["anchor"]["media"]["startMS"] += 1
        selected = self.sample.records[2]["content"]
        selected["links"].reverse()
        selected["payload"] = selection_payload(selected["links"], [])
        edge = self.sample.records[3]["content"]["edge"]
        edge["from"], edge["to"] = edge["to"], edge["from"]
        self.sample.records[:2] = reversed(self.sample.records[:2])
        self.sample.receipts[0]["versions"].reverse()
        self.sample.write(self.b)
        result = self.both(self.a, self.b)
        self.assertFalse(result["equivalent"])
        self.assertEqual(result["differences"][:2], ["/order/0", "/order/1"])
        for suffix in ("/content/title", "/media/startMS", "/content/payload",
                       "/edge/from/revision", "/links/0/revision", "/versions/0/revision"):
            self.assertTrue(any(p.endswith(suffix) for p in result["differences"]), suffix)
        for marker in ("PRIVATE_FIELD", "SENSITIVE_CHANGE", "SENSITIVE_TITLE"):
            self.assertNotIn(marker, json.dumps(result))

    def test_insert_remove_and_comparison_limit(self):
        self.sample.records.append(record(6, 16))
        self.sample.receipts.append({"id": uid(203), "fingerprint": digest(b"3"), "versions": [reference(6, 16)]})
        self.sample.write(self.b)
        expected = ["/order/length", "/receipts/" + uid(203), "/records/" + uid(16)]
        self.assertEqual(self.both(self.a, self.b)["differences"], expected)
        self.assertEqual(self.both(self.b, self.a)["differences"], expected)
        self.sample.records[0]["content"]["fields"].update({f"extra-{i}": "x" for i in range(1100)})
        self.sample.write(self.b)
        result = self.both(self.a, self.b)
        self.assertEqual(result["differenceCount"], 1103)
        self.assertEqual(len(result["differences"]), 1000)
        self.assertNotIn("extra-", json.dumps(result))

    def test_missing_disallowed_and_malformed_fields(self):
        cases = [
            (["schema"], True), (["recordedMS"], 1 << 63), (["recordedMS"], False),
            (["library"], uid(9)), (["kind"], "not.valid!"), (["author"], 7),
            (["content", "fields"], {"field": False}), (["content", "validUntilMS"], 9),
            (["content", "uncertaintyMS"], -1), (["content", "knownMS"], "today"),
            (["content", "payload"], "*invalid*"), (["content", "original"], digest(b"missing")),
            (["content", "text"], "\ud800"), (["content", "fragments"], {}), (["content", "links"], {}),
            (["content", "unrecognizedKey"], "future data"),
            (["content", "fragments", 1, "id"], uid(100)),
            (["content", "fragments", 0, "anchor", "text", "utf16"], 1),
            (["content", "fragments", 0, "anchor", "text", "prefix"], "x"),
            (["content", "fragments", 0, "anchor", "text", "suffix"], "x"),
            (["content", "fragments", 1, "anchor", "media", "track"], True),
            (["content", "fragments", 1, "anchor", "media", "startMS"], 80000),
            (["content", "fragments", 1, "anchor", "media", "rate"], 3),
            (["content", "fragments", 2, "anchor", "pdf", "page"], 1.2),
            (["content", "fragments", 2, "anchor", "pdf", "rotation"], 91),
            (["content", "fragments", 2, "anchor", "pdf", "width"], 1),
            (["content", "fragments", 3, "anchor", "web", "snapshot"], digest(b"absent")),
            (["content", "fragments", 3, "anchor", "web", "url"], "https://user:pwd@example.invalid"),
            (["content", "fragments", 4, "anchor", "record", "key"], ""),
            (["content", "fragments", 5, "anchor", "node", "id"], "unknown"),
        ]
        for path, value in cases:
            with self.subTest(path=path, value=value):
                package = copy.deepcopy(self.sample)
                parent = package.records[0]
                for key in path[:-1]:
                    parent = parent[key]
                parent[path[-1]] = value
                package.write(self.b, reformat=True)
                self.invalid(self.b)

    def test_history_and_reference_integrity(self):
        for field, value in (("previous", uid(12)), ("space", "work"), ("recordedMS", 1),
                             ("kind", "claim"), ("revision", uid(11)), ("schema", 0)):
            with self.subTest(field=field):
                package = copy.deepcopy(self.sample)
                package.records[-1][field] = value
                package.write(self.b)
                self.invalid(self.b)
        for ref in (reference(1, 15), reference(2, 11), reference(1, 11, 999), reference(99, 999)):
            with self.subTest(ref=ref):
                package = copy.deepcopy(self.sample)
                package.records[3]["content"]["edge"]["to"] = ref
                package.write(self.b)
                self.invalid(self.b)

    def test_combining_character_and_crlf_boundaries(self):
        c = self.sample.records[0]["content"]
        fragment = c["fragments"][0]
        anchor = fragment["anchor"]["text"]
        for text in ("e\u0301", "\r\n", "x\ufe0f", "🧑🏽"):
            with self.subTest(text=text):
                c["text"] = fragment["quote"] = text
                anchor.update(utf16=0, prefix="", suffix="", length=len(text.encode("utf-16-le")) // 2)
                self.sample.write(self.b)
                self.assertTrue(self.both(self.b)["valid"])
                fragment["quote"] = text[0]
                anchor.update(length=len(text[0].encode("utf-16-le")) // 2)
                self.sample.write(self.b)
                self.invalid(self.b)

    def test_selection_order_exclusions_and_receipts(self):
        selected = self.sample.records[2]["content"]
        original = selected["payload"]
        items = selected["links"]
        for bad in (selection_payload(items[::-1], []), selection_payload(items, [items[0]]),
                    selection_payload(items, [reference(1, 11, 999)]), selection_payload(items, [reference(2, 11)])):
            selected["payload"] = bad
            self.sample.write(self.b)
            self.invalid(self.b)
        selected["payload"] = original
        for ref in (reference(1, 11, 100), reference(1, 11), reference(1, 12)):
            package = copy.deepcopy(self.sample)
            package.receipts[1]["versions"] = [ref]
            package.write(self.b)
            self.invalid(self.b)
        duplicate = copy.deepcopy(self.sample)
        duplicate.receipts[1]["id"] = duplicate.receipts[0]["id"]
        duplicate.write(self.b)
        self.invalid(self.b)
        self.sample.receipts.clear()
        self.sample.write(self.b)
        self.invalid(self.b)
        self.sample.partial = True
        self.sample.write(self.b)
        self.assertEqual(self.both(self.b)["inventory"]["receipts"], 0)

    def test_file_integrity_and_jsonl_framing(self):
        key = self.manifest["records"][0]
        data = (self.a / (key + ".jsonl")).read_bytes()
        for raw in (data[:-1], data + b"\n", b'{"a":1,"a":2}\n', b'{"x":1e999}\n', b'{"x":NaN}\n'):
            altered = digest(raw)
            (self.a / (altered + ".jsonl")).write_bytes(raw)
            self.manifest["records"] = [altered]
            (self.a / "manifest.json").write_bytes(encoded(self.manifest))
            self.invalid(self.a)
        self.sample.write(self.a)
        blob = self.a / (self.sample.blob + ".bin")
        blob.write_bytes(b"x" * len(self.sample.original))
        self.invalid(self.a)
        blob.unlink()
        outside = self.root / "synthetic.bin"
        outside.write_bytes(self.sample.original)
        blob.symlink_to(outside)
        self.invalid(self.a)

    def test_no_plaintext_in_scratch_and_recheck_changed_rows(self):
        private = self.root / "scratch"
        private.mkdir(mode=0o700)
        with ExitStack() as stack:
            state = verify.DiskIndex(stack, private, self.a, True)
            verify.inspect(self.a, state)
            for scratch in private.iterdir():
                data = scratch.read_bytes()
                self.assertNotIn(b"SYNTHETIC_", data)
                self.assertNotIn(b"PRIVATE_FIELD", data)
            pointer = next(state.rows("records"))[1]
            path = self.a / (self.manifest["records"][0] + ".jsonl")
            path.write_bytes(path.read_bytes().replace(b"SYNTHETIC_TITLE", b"SYNTHETIC_OTHER"))
            with self.assertRaises(verify.Invalid):
                state.reread("records", pointer)

    def test_cli_exit_codes_read_only_and_cleanup(self):
        temporary = self.root / "scratch"
        temporary.mkdir()
        env = dict(os.environ, TMPDIR=str(temporary))
        self.sample.records[-1]["content"]["title"] = "changed"
        self.sample.write(self.b)
        before = {p.name: digest(p.read_bytes()) for p in self.a.iterdir()}
        for code, args in ((0, [self.a]), (2, [self.a, "--compare", self.b]), (1, [self.root / "absent"])):
            result = subprocess.run([sys.executable, "-B", HERE / "verify.py", "--bounded", *args],
                                    capture_output=True, env=env, timeout=15)
            self.assertEqual(result.returncode, code, result.stderr)
            self.assertEqual(json.loads(result.stdout)["valid"], code != 1)
            self.assertEqual(list(temporary.iterdir()), [])
        self.assertEqual(before, {p.name: digest(p.read_bytes()) for p in self.a.iterdir()})


if __name__ == "__main__":
    unittest.main()

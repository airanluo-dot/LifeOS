#!/usr/bin/env python3
"""Exercise the portable control package with a fresh synthetic, source-only study."""
import argparse
import base64
import copy
import csv
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import zipfile

import verify_exchange


FORMATS = ("json", "yaml", "md", "csv", "zip")
PARTS = (("artifacts",), ("runs",), ("runs", "artifacts"), ("tools",),
         ("workflows", "agents", "tools"), ("agents",))


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


class Lab:
    def __init__(self, binary, root):
        self.binary, self.root = binary, root
        self.env = {"PATH": os.defpath, "HOME": str(root), "TMPDIR": str(root), "LC_ALL": "C"}
        if "LD_LIBRARY_PATH" in os.environ:
            self.env["LD_LIBRARY_PATH"] = os.environ["LD_LIBRARY_PATH"]

    def run(self, *args, reject=False):
        p = subprocess.run([self.binary, *map(str, args)], cwd=self.root, env=self.env,
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=120)
        # A signal or a crash does not count as a clean rejection.
        require(p.returncode == int(reject), f"Unexpected exit {p.returncode} in {args[:2]}")
        if reject:
            require(b"LifeOS:" in p.stderr and b"synthetic-key" not in p.stderr, "Unsafe diagnostic")
        return p

    def control(self, *args):
        return json.loads(self.run("control", *args).stdout)

    def study(self):
        directory = self.root / "Study"
        db = directory / "LifeOS.sqlite"
        current = self.control("sample", directory)
        for gate in (False, True):
            report = self.control("preview", db, current["ref"])
            preview = report["preview"]
            require([x["text"] for x in preview["excerpts"]] ==
                    ["先试两周", "周三晚复习", "我决定每周三晚长期复习"], "Synthetic sources changed")
            require([a["value"]["profile"]["provider"] for a in preview["agents"]] == ["source"] * 3,
                    "This test permits only local comparison")
            tools = preview["requiredTools"]
            require(tools == preview["offeredTools"] and len(tools) == int(not gate) and
                    all(t.endswith("/lifeos_search") for t in tools), "Unexpected tool scope")
            require(("gate" in preview) == gate, "Wrong approval checkpoint")
            args = ["run", db, current["ref"], "--review", report["sha256"], "--read", "--write"]
            for tool in tools:
                args.extend(["--tool", tool])
            if gate:
                args.extend(["--gate", preview["gate"]["id"]])
            current = self.control(*args)
        require(current["value"]["state"] == "completed", "Study failed")
        path = self.root / "StudyRun.json"
        self.control("export", db, current["ref"], path, "--include-outputs")
        bundle = json.loads(path.read_bytes())
        require(len(bundle["artifacts"]) == 7 and len(bundle["runs"]) == 1 and
                not any(r["kind"] == "model" for r in bundle["runs"][0]["receipts"]), "Unexpected history")
        return path, bundle

    def history(self, bundle):
        db = self.root / "Study" / "LifeOS.sqlite"
        archive = self.root / "SourceHistory"
        self.run("export", db, archive)
        manifest = json.loads((archive / "manifest.json").read_bytes())
        run = bundle["runs"][0]
        expected = []
        # The archive records the true append order, including checkpoints
        # with identical timestamps. Do not infer it from status or duration.
        for block in manifest["records"]:
            require(len(block) == 64 and all(x in "0123456789abcdef" for x in block), "Bad block name")
            path = archive / (block + ".jsonl")
            require(digest(path) == block, "Archive checksum")
            for line in path.read_bytes().splitlines():
                record = json.loads(line)
                if record["id"] != run["id"]:
                    continue
                ref = (f"lifeos://library/{record['library']}/object/{record['id']}"
                       f"?v=1&revision={record['revision']}")
                payload = json.loads(base64.b64decode(record["content"]["payload"], validate=True))
                expected.append({"ref": ref, "value": payload})
        expected.reverse()
        require(len(expected) > 20 and expected[0]["value"] == run, "Expected multiple history pages")
        oldest = expected[-1]["ref"]
        require(self.control("history", db, oldest) == expected, "Legacy history order or contents changed")

        cursor = expected[0]["ref"]
        seen = []
        while cursor:
            size = 7 if seen else 1
            page = self.control("history", db, cursor, "--limit", size)
            items = page["items"]
            require(0 < len(items) <= size and items[0]["ref"] == cursor, "Lost history focus")
            seen.extend(items)
            require(len(seen) <= len(expected), "Repeated continuation")
            cursor = page.get("next")
        require(seen == expected, "Missing, reordered or duplicated checkpoints")
        old = self.control("history", db, oldest, "--limit", 1_000)
        require(old["items"] == [expected[-1]] and not old.get("next"), "Old pin followed a newer version")
        for limit in (-1, 0, 1_001):
            bad = self.run("control", "history", db, oldest, "--limit", limit, reject=True)
            require(b"invalidRange" in bad.stderr and not bad.stdout, "Invalid page size was not rejected")
        foreign = oldest.replace(manifest["library"], "00000000-0000-0000-0000-000000000000")
        bad = self.run("control", "history", db, foreign, "--limit", 1, reject=True)
        require(b"wrongLibrary" in bad.stderr and not bad.stdout, "Cross-library page request")
        return len(seen)

    def matrix(self, original, bundle):
        baseline = verify_exchange.read(original)
        files = {"json": original}
        for source in FORMATS:
            require(self.control("inspect", files[source])["bundle"] == bundle, "Swift decoded different data")
            for target in FORMATS:
                path = self.root / f"{source}-to-{target}.{target}"
                self.control("convert", files[source], path)
                require(verify_exchange.read(path) == baseline, f"Changed fields from {source} to {target}")
                files.setdefault(target, path)
                if target == "zip":
                    with zipfile.ZipFile(path) as archive:
                        require(archive.namelist() == ["control.json"] and archive.testzip() is None and
                                json.loads(archive.read("control.json")) == bundle, "ZIP content mismatch")
                if target == "csv":
                    with path.open(encoding="utf-8", newline="") as stream:
                        for row in csv.reader(stream, strict=True):
                            require(len(row) == 4 and not any(c.startswith(("+", "-", "=", "@")) for c in row),
                                    "Unsafe spreadsheet cell")
        return files

    def subsets(self, bundle):
        path = self.root / "Part.json"
        for groups in PARTS:
            part = {k: v if k in ("format", "version", *groups) else [] for k, v in bundle.items()}
            path.write_text(json.dumps(part), encoding="utf-8")
            require(self.control("inspect", path)["bundle"] == part, f"Rejected valid subset {groups}")

    def malformed(self, bundle):
        run = bundle["runs"][0]
        steps = run["steps"]
        positions = {a["record"]["id"]: i for i, a in enumerate(bundle["artifacts"])}
        report = positions[steps[6]["output"]["object"]]
        condition = positions[steps[1]["output"]["object"]]
        selection = positions[steps[7]["output"]["object"]]
        body = bundle["artifacts"][report]["record"]["content"]
        prefix = f"artifacts.{report}.record.content"
        payload = base64.b64decode(body["payload"], validate=True)
        require(payload.startswith(b"{"), "Expected a finding index")
        duplicate = base64.b64encode(b'{"version":1,' + payload[1:]).decode()
        blank = "00000000-0000-0000-0000-000000000000"
        changes = [
            ("runs.0.version", 2),
            ("runs.0.steps.3.parentID", steps[0]["id"]),
            ("runs.0.steps.3.name", "Unrelated name"),
            ("runs.0.steps.3.kind", "organize"),
            ("runs.0.steps.2.output", steps[3]["output"]),
            ("runs.0.outputs", []),
            ("runs.0.receipts", []),
            ("runs.0.receipts.0.kind", "human"),
            ("runs.0.receipts.0.resultDigest", "0" * 64),
            ("runs.0.toolBindings", []),
            ("runs.0.toolBindings", run["toolBindings"] * 2),
            ("runs.0.toolBindings.0.version", 1.0),
            ("tools", []),
            ("tools.0.manifest", bundle["tools"][0]["manifest"] + " "),
            ("workflows.0.nodes.0.agentID", blank),
            ("workflows.0.nodes.0.arguments", '{"query":"","password":"synthetic-key"}'),
            ("workflows.0.nodes.1.arguments", '{"token":"synthetic-key"}'),
            ("workflows.0.nodes.1.tool", "lifeos_read"),
            ("workflows.0.nodes.2.inputIndices", [2, 3]),
            (f"artifacts.{selection}.record.content.payload", "e30="),
            (f"artifacts.{condition}.record.content.text", "false"),
            (f"artifacts.{report}.record.schema", True),
            (prefix + ".payload", duplicate),
            (prefix + ".fields.runID", blank),
            (prefix + ".fields.stepID", steps[3]["id"]),
            (prefix + ".fragments.0.quote", "Changed"),
            (prefix + ".fragments.0.anchor.text.utf16", 2**63 - 1),
            (prefix + ".fragments.0.anchor.text.length", 2**63 - 1),
            (prefix + ".links", list(reversed(body["links"]))),
            (prefix + ".links", body["links"][:-1]),
            (prefix + ".links", body["links"][:-1] + [steps[0]["output"]]),
        ]
        path = self.root / "Malformed.json"
        for location, value in changes:
            document = copy.deepcopy(bundle)
            current = document
            *parents, key = location.split(".")
            for name in parents:
                current = current[int(name) if isinstance(current, list) else name]
            require(json.dumps(current[key]) != json.dumps(value), f"Unchanged test case {location}")
            current[key] = value
            path.write_text(json.dumps(document), encoding="utf-8")
            try:
                self.run("control", "inspect", path, reject=True)
            except RuntimeError as error:
                raise RuntimeError(f"Failed rejection at {location}") from error
        return len(changes)

    def import_and_restore(self, files, bundle):
        destination = self.root / "Target"
        other = self.control("sample", destination)
        db = destination / "LifeOS.sqlite"
        before = self.control("list", db, "imports")
        denied = self.run("control", "import", db, files["json"], "--confirm", "0" * 64, reject=True)
        require(b"stalePreview" in denied.stderr and self.control("list", db, "imports") == before,
                "Stale approval changed the target library")
        old = bundle["workflows"][0]
        taken = {a["id"] for a in bundle["agents"]} | {old["id"]}
        imported = {}
        for path in files.values():
            checksum = digest(path)
            copy_info = self.control("import", db, path, "--confirm", checksum)
            archive = copy_info["archive"]
            imported[archive["object"]] = checksum
            require(archive["library"] == other["value"]["workflow"]["library"] != bundle["runs"][0]["workflow"]["library"],
                    "Expected a different destination library")
            target = copy_info["workflows"][0]
            for pin in [*copy_info["agents"], target]:
                require(pin["library"] == archive["library"] and pin["object"] not in taken,
                        "Reused library or definition identity")
                taken.add(pin["object"])
            mapping = {a["id"]: b["object"] for a, b in zip(bundle["agents"], copy_info["agents"], strict=True)}
            graph = self.control("show", db, target["object"])["value"]
            expected = copy.deepcopy(old)
            expected["id"] = target["object"]
            for node in expected["nodes"]:
                if "agentID" in node:
                    node["agentID"] = mapping[node["agentID"]]
            require(graph == expected, "Workflow links or node identities changed")
        require(len(imported) == len(files), "Archive identity reused")
        require([r["ref"] for r in self.control("list", db, "runs")] == [other["ref"]], "Activated foreign history")
        issue_count = json.loads(self.run("check", db).stdout)["issueCount"]
        require(issue_count == 0, "Target integrity")
        backup = self.root / "Archive"
        restored = self.root / "Restored.sqlite"
        self.run("export", db, backup)
        self.run("restore", backup, restored)
        issue_count += json.loads(self.run("check", restored).stdout)["issueCount"]
        require(issue_count == 0, "Restored integrity")
        for kind in ("agents", "workflows", "runs", "imports"):
            require(self.control("list", db, kind) == self.control("list", restored, kind),
                    f"Archive changed {kind}")
        baseline = verify_exchange.read(files["json"])
        restored_count = 0
        for i, record in enumerate(self.control("list", restored, "imports")):
            if record["id"] not in imported:
                continue
            fields = record["content"]["fields"]
            require(fields["trust"] == "unverified" and fields["checksum"] == imported.pop(record["id"]),
                    "Original receipt changed")
            pin = (f"lifeos://library/{record['library']}/object/{record['id']}"
                   f"?v=1&revision={record['revision']}")
            output = self.root / f"Restored-{i}.zip"
            self.control("export", restored, pin, output)
            require(verify_exchange.read(output) == baseline, "Inert package changed on restore")
            restored_count += 1
        require(not imported, "Missing archived package")
        return restored_count, issue_count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path, help="Locally built lifeos executable")
    binary = parser.parse_args().executable.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="lifeos-exchange-") as directory:
        lab = Lab(binary, Path(directory))
        original, bundle = lab.study()
        history = lab.history(bundle)
        lab.subsets(bundle)
        files = lab.matrix(original, bundle)
        rejected = lab.malformed(bundle)
        restored, issues = lab.import_and_restore(files, bundle)
        print(json.dumps({"provider": bundle["agents"][0]["profile"]["provider"],
                          "conversions": len(files) ** 2, "subsets": len(PARTS), "checkpoints": history,
                          "rejectedVariants": rejected, "restoredPackages": restored, "integrityIssues": issues}))


if __name__ == "__main__":
    main()

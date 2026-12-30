#!/usr/bin/env python3
"""Exercise real CLI merge, recovery and authorization with synthetic local fixtures."""
import argparse
import base64
from collections import Counter
import hashlib
import json
from pathlib import Path
import tempfile
from uuid import uuid4

from test_control import ref
from test_exchange_roundtrip import Lab, digest, require
import verify

ROOT = Path(__file__).resolve().parents[1]


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def new_id():
    return str(uuid4()).upper()


def record(library, object_id, title):
    return dict(library=library, id=object_id, revision=new_id(), kind="note", schema=1, space="study",
                author="user", reason="synthetic", recordedMS=1770000000000,
                content=dict(title=title, text="Local fixture", fields={}, fragments=[], links=[]))


def pin(row):
    return dict(library=row["library"], object=row["id"], revision=row["revision"])


def receipt(request, label, records):
    # These opaque command digests belong to the small archive fixture. No
    # control run, permission or provider result is constructed by the script.
    return dict(id=request, fingerprint=hashlib.sha256(label.encode()).hexdigest(), versions=list(map(pin, records)))


def archive(folder, records, receipts):
    folder.mkdir()

    def block(rows):
        data = b"".join(encode(row) + b"\n" for row in rows)
        key = hashlib.sha256(data).hexdigest()
        (folder / (key + ".jsonl")).write_bytes(data)
        return [key]

    manifest = dict(format="org.lifeos.archive", version=1, partial=False, library=records[0]["library"],
                    versions=len(records), records=block(records), receipts=block(receipts), originals={})
    (folder / "manifest.json").write_bytes(encode(manifest))
    return folder


def fixtures(root):
    source, object_id, pair, trash = (new_id() for _ in range(4))
    old, kept = record(source, object_id, "Before"), record(source, new_id(), "Survivor")
    old["content"]["fields"]["locked"] = "true"
    peer = record(new_id(), object_id, "Unrelated")
    marker = record(source, new_id(), "Erasure")
    marker.update(kind="org.lifeos.erasure", space="restricted", reason="trash.empty")
    marker["content"].update(text="", fields={"deleted": "true"}, payload=base64.b64encode(
        encode(dict(objects=[object_id], requests=[pair, trash]))).decode("ascii"))
    # After erasure the original command receipt covers only the surviving item.
    before = archive(root / "Before", [old, kept], [receipt(pair, "pair", [old, kept])])
    after = archive(root / "After", [kept, marker],
                    [receipt(pair, "pair", [kept]), receipt(new_id(), "erase", [marker])])
    other = archive(root / "Other", [peer], [receipt(pair, "peer", [peer])])
    return (before, other, after), old, pair, trash


def cli(lab, *args):
    return json.loads(lab.run(*args).stdout)


def merge_checks(lab, data, baseline=False):
    sources, old, pair, trash = data
    summaries = {}
    for label, order in (("oldFirst", sources), ("erasedFirst", sources[::-1])):
        folder = lab.root / (("baseline-" if baseline else "current-") + label)
        folder.mkdir()
        db, merged = folder / "Merge.sqlite", folder / "Merged"
        require(cli(lab, "compose", db, *order)["issueCount"] == 0, "Composition integrity")
        routes = cli(lab, "routes", db, ref(pin(old)))
        lab.run("export", db, merged)
        stats, model = verify.inspect(merged)
        records = [model["records"][key] for key in model["order"]]
        history = [r for r in records if r["content"]["title"] == "Before"]
        others = [r for r in records if r["content"]["title"] == "Unrelated"]
        marker, = [r for r in records if r["kind"] == "org.lifeos.erasure"]
        status = json.loads(base64.b64decode(marker["content"]["payload"], validate=True))
        retired = set(status["requests"])
        require(routes == [ref(pin(history[0]))] and history[0]["content"] == old["content"], "Lost owner history")
        require(status["objects"] == [old["id"]] and retired >= {pair, trash}, "Lost erasure history")
        require(len(others) == 1 and not others[0]["content"]["fields"], "Restriction crossed library boundary")
        reused = [r["content"]["title"] for r in records if r["id"] == old["id"] and "previous" not in r]
        protected = len(history) == 2 and history[1]["content"]["fields"] == {"locked": "true", "memory": "quarantined"}
        summaries[label] = dict(versions=stats["versions"], protected=protected,
                                retiredRequests=len(retired), reusedBy=reused)
        if baseline:
            continue
        require(not reused and protected, "Old evidence lacks separate identity, lock or quarantine")
        require(history[1]["previous"] == history[0]["revision"], "Rewritten evidence")
        alias, = retired - {pair, trash}
        require(model["receipts"][alias]["versions"][0] == pin(history[0]) and
                len(model["receipts"][pair]["versions"]) == 1, "Lost split receipt or retired alias")
        restored = folder / "Restored.sqlite"
        require(cli(lab, "restore", merged, restored)["issueCount"] == 0, "Restored merge integrity")
        again = folder / "AfterRestore"
        lab.run("export", restored, again)
        require(verify.verify(merged, again, bounded=True)["equivalent"], "Round-trip changed merged history")
        summaries[label]["verifiedAfterRestore"] = True
    return summaries


def pending_tool(lab):
    refusals = Counter()

    def denied(error, *args):
        result = lab.run("control", *args, reject=True)
        require(not result.stdout and error.encode() in result.stderr, "Incorrect rejection: " + error)
        refusals[error] += 1

    sample = lab.control("sample", lab.root / "Study")
    original = lab.root / "Study" / "LifeOS.sqlite"
    template = json.loads((ROOT / "Examples/Control/Study.json").read_bytes())
    manifest = ROOT / "Examples/Toolbox/MatchLines/tool.json"
    tool = json.loads(manifest.read_bytes())
    require(tool["operation"] == "matchingLines" and tool["capabilities"] == ["readSelection"], "Tool changed")
    graph, = template["workflows"]
    gate, = [n for n in graph["nodes"] if n["kind"] == "approval"]
    call, = [n for n in graph["nodes"] if n["kind"] == "tool"]
    worker, = [a for a in template["agents"] if a["id"] == call["agentID"]]
    worker["tools"] = [tool["id"]]
    gate.pop("parentID", None)
    gate.update(inputIndices=[1], instruction="Check the selected synthetic excerpt.")
    call.update(tool=tool["id"], inputIndices=[1], arguments='{"index":1,"query":"试"}')
    graph.update(nodes=[gate, call], edges=[{"id": new_id(), "from": gate["id"], "to": call["id"],
                                            "route": "always", "mapping": "orderOnly"}])
    template.update(agents=[worker], tools=[dict(version=1, manifest=manifest.read_text(encoding="utf-8"))])
    package = lab.root / "ToolGate.json"
    package.write_bytes(encode(template))

    def install(db):
        review = lab.control("tools", "install", db, manifest)
        lab.control("tools", "install", db, manifest, "--allow", "readSelection", "--confirm", review["sha256"])

    def reviewed(db, route):
        review = lab.control("preview", db, route)
        preview = review["preview"]
        require([a["value"]["profile"]["provider"] for a in preview["agents"]] == ["source"], "Unexpected provider")
        grant, = preview["requiredTools"]
        require(preview["offeredTools"] == [grant] and grant.endswith("/" + tool["id"]), "Unexpected grants")
        return review, ["run", db, route, "--review", review["sha256"], "--read", "--write", "--tool", grant]

    install(original)
    installed = lab.control("import", original, package, "--confirm", digest(package))
    created = lab.control("request", original, ref(installed["workflows"][0]), *map(ref, sample["value"]["inputs"]))
    _, command = reviewed(original, created["ref"])
    pending = lab.control(*command)
    require(pending["value"]["state"] == "awaitingApproval" and not pending["value"]["receipts"], "Expected gate")
    previous, _ = reviewed(original, pending["ref"])
    snapshot = lab.root / "Pending"
    lab.run("export", original, snapshot)
    verify.inspect(snapshot)
    merged = lab.root / "Combined.sqlite"
    require(cli(lab, "compose", merged, snapshot, snapshot)["issueCount"] == 0, "Pending merge integrity")
    routes = cli(lab, "routes", merged, pending["ref"])
    require(len(set(routes)) == len(routes) == 2, "Ambiguous or missing gate")
    for route in routes:
        denied("toolDenied", "preview", merged, route)
    install(merged)
    kinds = []
    external = 0
    for route in routes:
        review, command = reviewed(merged, route)
        require(review["preview"]["recovered"], "Recovery not disclosed")
        command.extend(["--gate", review["preview"]["gate"]["id"]])
        prior = command.copy()
        prior[prior.index("--review") + 1] = previous["sha256"]
        denied("stalePreview", *prior, "--recovered")
        denied("approvalRequired", *command)
        done = lab.control(*command, "--recovered")["value"]
        require(done["state"] == "completed" and done["toolBindings"] == pending["value"]["toolBindings"],
                "Recovered execution diverged")
        external += sum(r["external"] for r in done["receipts"])
        require(not external and all(r["state"] == "completed" for r in done["receipts"]), "Unexpected delivery")
        kinds.append([r["kind"] for r in done["receipts"]])
    require(kinds == [["human", "tool"]] * len(routes), "Wrong receipt count or ordering")
    require(lab.control("show", original, pending["value"]["id"]) == pending, "Source run changed")
    require(cli(lab, "check", merged)["issueCount"] == 0, "Completed merge integrity")
    return dict(routes=len(routes), refusals=refusals, receiptKinds=kinds, sourceUnchanged=True, externalCalls=external)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--baseline", type=Path, help="Optional older CLI for the same archive inputs")
    args = parser.parse_args()
    binary = args.executable.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="lifeos-composition-") as tmp:
        root = Path(tmp)
        data = fixtures(root)
        initial = [verify.inspect(path) for path in data[0]]
        results = dict(fixture="synthetic", cliSHA256=digest(binary))
        if args.baseline:
            prior = args.baseline.resolve(strict=True)
            results["baseline"] = dict(cliSHA256=digest(prior), archive=merge_checks(Lab(prior, root), data, True))
        lab = Lab(binary, root)
        results["archive"] = merge_checks(lab, data)
        require(initial == [verify.inspect(path) for path in data[0]], "Source archive changed")
        results["pendingTool"] = pending_tool(lab)
        print(json.dumps(results, sort_keys=True, indent=2))


if __name__ == "__main__":
    main()

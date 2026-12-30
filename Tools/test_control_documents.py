#!/usr/bin/env python3
"""Two model workers with real JSON/Markdown contracts. The default run only checks preparation."""
import argparse
import json
from pathlib import Path
import shutil
import tempfile

import test_control as check
from test_control import control, require, ref, sha


def exercise(opts, temp):
    definition = check.ROOT / "Examples/Control/Document.json"
    source = control("inspect", definition)["bundle"]
    require(source["agents"][0]["jsonKeys"] == ["excerpt"], "missing required key")
    live = opts.lms or opts.server
    report = {"fixture": "synthetic", "provider": "preparation only", "modelCalls": 0}
    if live:
        require(live.is_absolute() and opts.weights and opts.weights.is_absolute(), "absolute paths required")
        require(sha(opts.weights) == check.WEIGHTS_SHA, "unapproved GGUF")
        report.update(provider="LM Studio loopback" if opts.lms else "llama.cpp loopback",
                      weightsSHA256=check.WEIGHTS_SHA)
        # This temporary copy is never persisted to the developer's library.
        for worker in source["agents"]:
            worker["environment"]["allowLoopback"] = True
            worker["profile"].update(provider="lmStudio", endpoint=check.ENDPOINT, model=check.MODEL,
                contextTokens=8192, inputUSDPerMillion=0, outputUSDPerMillion=0, timeoutSeconds=600, qwenNoThink=True)
        definition = temp / "Local.json"
        definition.write_text(json.dumps(source, ensure_ascii=False), encoding="utf-8")
    original = control("sample", temp / "Study")
    db = temp / "Study/LifeOS.sqlite"
    pdf = original["value"]["inputs"][1]
    installed = control("import", db, definition, "--confirm", sha(definition))
    flow = ref(installed["workflows"][0])
    run = control("request", db, flow, ref(pdf))
    review = control("preview", db, run["ref"])
    preview = review["preview"]
    require([v["text"] for v in preview["excerpts"]] == ["周三晚复习"], "unexpected selection")
    require(not preview["offeredTools"], "unexpected tools")
    first, mapped, branch, second, missing = preview["workflow"]["value"]["nodes"]
    require(second["requireAllInputs"] and [n["kind"] for n in (first, mapped, branch, second, missing)]
            == ["agent", "map", "condition", "agent", "approval"], "graph shape")
    require(preview["assignments"][first["id"]] == [pdf] and preview["assignments"][second["id"]] == [],
            "direct assignment unexpectedly widened")
    report.update(workers=2, directInputs=[1, 0], formats=["json", "markdown"])
    if not live:
        require(not opts.record, "do not record a non-executed model run")
        require(check.cli("check", db)["issueCount"] == 0, "library integrity")
        return report
    session = (check.lm_studio(opts.lms, opts.weights, report) if opts.lms
               else check.local_service(opts.server, opts.weights, temp))
    with session:
        trace = []
        result = control("run", db, run["ref"], "--review", review["sha256"], "--read", "--write",
                         "--stream", "--loopback", check.ENDPOINT, trace=trace)
    final = result["value"]
    if final["state"] != "completed":
        # Report bounded state and error codes. Never echo the provider's body or internal diagnostics.
        summary = [(step["state"], step.get("error")) for step in final["steps"]]
        raise RuntimeError("model run: " + str(final.get("error")) + " " + str(summary))
    require([s["state"] for s in final["steps"]] == ["completed"] * 4 + ["skipped"], "branch behavior")
    require(final["steps"][3]["lineage"] == [pdf] and not final["steps"][3]["sources"],
            "mapped data must not authorize the underlying PDF")
    calls = [v for v in final["receipts"] if v["kind"] == "model" and v["state"] == "completed"]
    require(len(calls) == 2 and all(c["usage"]["outputTokens"] > 0 for c in calls), "missing model receipts")
    require({r["id"] for r in calls} == {row["call"] for row in trace if row["delta"]}, "stream missing")
    path = temp / "DocumentRun.json"
    control("export", db, result["ref"], path, "--include-outputs")
    bundle = control("inspect", path)["bundle"]
    contents = {row["record"]["id"]: row["record"]["content"] for row in bundle["artifacts"]}
    outputs = [contents[s["output"]["object"]] for s in final["steps"][:4]]
    require(json.loads(outputs[0]["text"]) == {"excerpt": "周三晚复习"}, "raw quote differs")
    require(outputs[1]["text"] == "周三晚复习" and outputs[2]["text"] == "true", "field mapping or predicate")
    require(outputs[3]["text"].strip() == "## 周三晚复习", "unexpected heading for synthetic inputs: " +
            json.dumps(outputs[3]["text"][:80], ensure_ascii=False))
    for value, fmt in zip((outputs[0], outputs[3]), ("json", "markdown")):
        require(value["fields"]["outputFormat"] == fmt and value["fields"]["facts"] == "unverified",
                "a generated document cannot assert evidence")
    require(check.cli("check", db)["issueCount"] == 0, "post-run integrity")
    report.update(modelCalls=2, usage=[row["usage"] for row in calls], streamEvents=len(trace),
                  states=[s["state"] for s in final["steps"]], title=outputs[3]["text"], sha256=sha(path))
    if opts.record:
        opts.record.mkdir(mode=0o700)
        shutil.copyfile(path, opts.record / path.name)
        (opts.record / "Result.json").write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("executable", type=Path)
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--lms", type=Path)
    group.add_argument("--server", type=Path)
    parser.add_argument("--weights", type=Path)
    parser.add_argument("--record", type=Path)
    args = parser.parse_args()
    check.BIN = args.executable.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="lifeos-document-") as folder:
        print(json.dumps(exercise(args, Path(folder)), ensure_ascii=False))

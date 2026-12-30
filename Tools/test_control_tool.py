#!/usr/bin/env python3
"""Exercise optional model-requested read via the scheduler. No model without --server."""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import shutil
import tempfile

import test_control as lab
from test_control import control, ref, require, sha
from test_control_mixed import LINUX_SERVER_SHA


def exercise(args, temp):
    template = lab.ROOT / "Examples/Control/ModelTool.json"
    require(sha(template) == "74ac42ede70193a348c6272fe31d37652acbee100b72f0f9375fae9a686223a6", "review template")
    original = control("sample", temp / "Study")
    db = temp / "Study/LifeOS.sqlite"
    audio = original["value"]["inputs"][0]
    installed = control("import", db, template, "--confirm", sha(template))
    requested = control("request", db, ref(installed["workflows"][0]), ref(audio))
    disclosure = control("preview", db, requested["ref"])
    preview = disclosure["preview"]
    require([v["text"] for v in preview["excerpts"]] == ["先试两周"], "selection")
    node, = preview["workflow"]["value"]["nodes"]
    grant = node["agentID"] + "/lifeos_read"
    require(node["kind"] == "agent" and node["offerTools"] and node["tool"] == "", "no fixed tool step")
    require(preview["assignments"] == {node["id"]: [audio]}, "scope")
    require(preview["requiredTools"] == [] and preview["offeredTools"] == [grant], "optional read only")
    agent, = preview["agents"]
    worker = agent["value"]
    profile = worker["profile"]
    require(worker["environment"]["maxToolRounds"] == 1 and not worker["environment"]["allowRemote"], "rounds")
    require(profile["endpoint"] == lab.ENDPOINT and profile["model"] == lab.MODEL and
            profile["provider"] == "lmStudio" and profile["responseFormat"] == "prompt", "target")
    cmd = ["run", db, requested["ref"], "--review", disclosure["sha256"], "--read", "--write"]
    control(*cmd, "--tool", grant, deny="approvalRequired")
    cmd += ["--loopback", lab.ENDPOINT, "--stream"]
    control(*cmd, "--tool", node["agentID"] + "/lifeos_search", deny="toolDenied")
    require(control("show", db, requested["ref"]) == requested, "rejection changed state")
    summary = dict(fixture="synthetic", cliSHA256=sha(lab.BIN), modelCalls=0, toolCalls=0,
                   fixedToolSteps=0, deniedApprovals=2, directInputs=1, templateSHA256=sha(template))
    if not args.server:
        require(lab.cli("check", db)["issueCount"] == 0, "integrity")
        return summary
    require(args.server.is_absolute() and args.weights.is_absolute(), "absolute paths required")
    require(sha(args.server) == LINUX_SERVER_SHA and sha(args.weights) == lab.WEIGHTS_SHA, "binary or weights")
    trace = []
    with lab.local_service(args.server, args.weights, temp):
        result = control(*cmd, "--tool", grant, trace=trace)
    run = result["value"]
    require(run["state"] == "completed", "model execution failed: " + str(run.get("error")))
    calls = run["receipts"]
    require([r["kind"] for r in calls] == ["model", "tool", "model"], "missing model-initiated tool call")
    first, tool, last = calls
    require(all(r["state"] == "completed" and r["nodeID"] == node["id"] and r["attempt"] == 1
                and r["outputBytes"] > 0 for r in calls), "unexpected operation")
    require(first["finishedMS"] <= tool["startedMS"] <= tool["finishedMS"] <= last["startedMS"], "order")
    projection = json.dumps({"index": 1, "kind": "audio", "status": "exact", "text": "先试两周"},
                            ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode()
    require(tool["name"] == "lifeos_read" and tool["outputBytes"] == len(projection)
            and tool["resultDigest"] == hashlib.sha256(projection).hexdigest(), "projection mismatch")
    require(all(not r["usage"]["estimated"] and "costUSD" not in r["usage"] for r in (first, last)), "usage")
    require(last["id"] in {event["call"] for event in trace if event["delta"]}, "no streamed result")
    require(lab.cli("check", db)["issueCount"] == 0, "integrity")
    path = temp / "ModelToolRun.json"
    control("export", db, result["ref"], path, "--include-outputs")
    bundle = json.loads(path.read_bytes())
    require(control("inspect", path)["bundle"] == bundle, "round-trip")
    require(not any(word in path.read_text() for word in ["个人安排", "周三晚复习", "我决定每周三晚长期复习"]),
            "outside selection")
    output, = bundle["artifacts"]
    report = output["record"]["content"]
    require(report["links"] == [audio] and report["fields"]["facts"] == "unverified", "source")
    entries = json.loads(base64.b64decode(report["payload"]))["entries"]
    entry, = [e for e in entries if e["origin"] == "model"]
    fragment, = [f for f in report["fragments"] if f["id"] == entry["fragment"]]
    require(entry["citations"] == [1] and "两周" in fragment["quote"], "unexpected model finding")
    summary.update(provider="llama.cpp b7348 loopback", serverSHA256=LINUX_SERVER_SHA,
                   weightsSHA256=lab.WEIGHTS_SHA, sha256=sha(path), modelCalls=2, toolCalls=1,
                   modelUsage=[r["usage"] for r in (first, last)], toolOutputBytes=len(projection),
                   projectionSHA256=tool["resultDigest"], streamEvents=len(trace),
                   modelFindings=[[fragment["quote"], entry["citations"]]],
                   history=len(control("history", db, result["ref"])))
    if args.record:
        args.record.mkdir(mode=0o700)
        shutil.copyfile(path, args.record / path.name)
        (args.record / "Result.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False) + "\n")
    return summary


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    for option in ("--server", "--weights", "--record"):
        parser.add_argument(option, type=Path)
    options = parser.parse_args()
    require(bool(options.server) == bool(options.weights), "specify both --server and --weights")
    require(not options.record or (options.server and not options.record.exists()), "fresh live run directory required")
    lab.BIN = options.executable.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="lifeos-model-tool-") as root:
        print(json.dumps(exercise(options, Path(root)), ensure_ascii=False))

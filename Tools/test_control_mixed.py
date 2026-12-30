#!/usr/bin/env python3
"""Exercise a reviewed model switch and selective retry with two real local models.

Without explicit server options this only tests the editing, versioning and permission boundary.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import shutil
import socket
import tempfile

import test_control as lab
from test_control import control, ref, require, sha

SMALL_SHA = "9465e63a22add5354d9bb4b99e90117043c7124007664907259bd16d043bb031"
LINUX_SERVER_SHA = "9e71430948b06d63d810313343583e831c9838c8199a6bcc7f67d297ac295016"


def save(path, value):
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def switch_model(temp):
    first = control("sample", temp / "Study", "--local", lab.MODEL, lab.ENDPOINT, "--qwen-no-think")
    db = temp / "Study/LifeOS.sqlite"
    initial = control("preview", db, first["ref"])
    old = initial["preview"]
    agents = old["agents"]
    worker = agents[1]
    require(worker["value"]["name"] == "日程复核员", "not the schedule reviewer")
    graph = old["workflow"]
    one, all_definitions = temp / "One.json", temp / "All.json"
    control("export", db, worker["ref"], one)
    control("export", db, graph["ref"], all_definitions)
    changed = json.loads(one.read_bytes())
    agent, = changed["agents"]
    original = sha(one)
    agent["profile"].update(provider="compatible", model=lab.SMALL_MODEL,
                            endpoint=lab.SMALL_ENDPOINT, maxOutputTokens=192, qwenNoThink=True)
    agent.update(verbatimEvidence=True, task="仅逐字摘录第 1 条的完整中文原文作为 statement，引用 1。不要改写或解释。")
    save(one, changed)
    control("update", db, worker["ref"], one, "--confirm", original, deny="stalePreview")
    new = control("update", db, worker["ref"], one, "--confirm", sha(one))
    require(new["value"] == agent and new["ref"] != worker["ref"], "model update")
    require(control("show", db, worker["ref"]) == worker, "old agent changed")
    control("preview", db, first["ref"], deny="conflict")
    require(control("show", db, first["ref"]) == first, "old run changed")
    pins = [a["ref"] for a in agents]
    pins[1] = new["ref"]
    # The old graph export still contains the superseded agent.
    control("update", db, graph["ref"], all_definitions, "--confirm", sha(all_definitions),
            *pins, deny="stalePreview")
    whole = json.loads(all_definitions.read_bytes())
    whole["agents"] = [agent if a["id"] == agent["id"] else a for a in whole["agents"]]
    workflow, = whole["workflows"]
    daily, = [n for n in workflow["nodes"] if n.get("agentID") == agent["id"]]
    daily["inputIndices"] = [2]
    save(all_definitions, whole)
    updated = control("update", db, graph["ref"], all_definitions, "--confirm", sha(all_definitions), *pins)
    require(updated["ref"] != graph["ref"] and updated["value"] == workflow, "pin new workflow revision")
    require(control("show", db, graph["ref"]) == graph, "old workflow changed")
    pins = first["value"]["inputs"]
    run = control("request", db, updated["ref"], *map(ref, pins))
    current = control("preview", db, run["ref"])
    require(current["preview"]["assignments"][daily["id"]] == [pins[1]], "unreviewed assignment")
    require(current["sha256"] != initial["sha256"], "approval fingerprint unchanged")
    control("run", db, run["ref"], "--review", initial["sha256"], "--read", "--write", deny="stalePreview")
    # Refusing the second destination cannot first send a request to the first one.
    control("run", db, run["ref"], "--review", current["sha256"], "--read", "--write",
            "--tool", current["preview"]["requiredTools"][0], "--loopback", lab.ENDPOINT, deny="approvalRequired")
    require(control("show", db, run["ref"]) == run, "rejection must not reserve or dispatch")
    return db, run


def exercise(args, temp):
    db, run = switch_model(temp)
    summary = dict(fixture="synthetic", cliSHA256=sha(lab.BIN), changedAgents=1, repinnedWorkflows=1,
                   directInputs=[2, 1, 3], staleRejections=4, destinationRejections=1, modelCalls=0)
    if not args.lms:
        require(lab.cli("check", db)["issueCount"] == 0, "integrity")
        return summary
    print("Verified explicit agent and workflow revisions and rejected stale scopes.", flush=True)
    require(all(p.is_absolute() for p in (args.lms, args.server, args.weights, args.small)), "use absolute paths")
    require(sha(args.server) == LINUX_SERVER_SHA and sha(args.small) == SMALL_SHA and
            sha(args.weights) == lab.WEIGHTS_SHA, "use the reviewed binaries and weights")
    summary.update(weightsSHA256=lab.WEIGHTS_SHA, smallWeightsSHA256=SMALL_SHA, serverSHA256=LINUX_SERVER_SHA)
    trace = []
    with socket.socket() as port:
        port.bind(("127.0.0.1", 1234))
    with lab.local_service(args.server, args.small, temp, small=True):
        partial = lab.run_pass(db, run, True, trace, also_small=True)
    record = partial["value"]
    require(record["state"] == "waitingExternal", "expected offline checkpoint: " + str(record.get("error")))
    first = [r for r in record["receipts"] if r["kind"] == "model"]
    good, = [r for r in first if r["state"] == "completed"]
    bad, = [r for r in first if r["state"] == "failed"]
    require(len(first) == 2 and bad["name"] == lab.MODEL and bad.get("error") == "offline", "pre-connect phase")
    require(good["name"] == lab.SMALL_MODEL and good["provider"] == "compatible", "independent branch failed")
    require(max(r["startedMS"] for r in first) < min(r["finishedMS"] for r in first), "branches not concurrent")
    retained = record["steps"][3]["output"]
    print("Small model completed with LM Studio offline. Stopped the compatible server.", flush=True)
    with lab.lm_studio(args.lms, args.weights, summary):
        gate = lab.run_pass(db, partial, True, trace)
        require(gate["value"]["state"] == "awaitingApproval", "missing human gate")
        require(gate["value"]["steps"][3]["output"] == retained, "replayed successful step")
        result = lab.run_pass(db, gate, True, trace)
    summary.update(provider="LM Studio + llama.cpp compatible loopback", offlineFailures=1, modelCalls=3)
    lab.check_run(db, result, True, trace, temp, summary, mixed=True)
    calls = [r for r in result["value"]["receipts"] if r["kind"] == "model" and r["state"] == "completed"]
    require(calls[0] == good, "changed earlier receipt")
    summary["modelByCall"] = [{"provider": r["provider"], "model": r["name"]} for r in calls]
    if args.record:
        args.record.mkdir(mode=0o700)
        for suffix in ("json", "zip"):
            shutil.copyfile(temp / f"StudyRun.{suffix}", args.record / f"StudyRun.{suffix}")
        save(args.record / "Result.json", summary)
    return summary


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("executable", type=Path)
    for option in ("--lms", "--server", "--weights", "--small", "--record"):
        p.add_argument(option, type=Path)
    opts = p.parse_args()
    require(bool(opts.lms) == bool(opts.server) == bool(opts.weights) == bool(opts.small),
            "supply all four service options or none")
    require(not opts.record or opts.lms, "no generated record for a preparation check")
    lab.BIN = opts.executable.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="lifeos-mixed-") as folder:
        print(json.dumps(exercise(opts, Path(folder)), ensure_ascii=False))

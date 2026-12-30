#!/usr/bin/env python3
"""Cross-check the published synthetic runs offline. Never load a model or a library.

Checks consistency of the saved receipts, pinned outputs and claims in Result.json.
Only the live acceptance drivers can observe the service and delivery stream.
"""
from __future__ import annotations

import base64
from collections import Counter
import hashlib
import json
from pathlib import Path
import re

import verify_exchange

REPORTS = Path(__file__).resolve().parents[1] / "Reports/Control"
GGUF = "7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5"


SMALL_GGUF = "9465e63a22add5354d9bb4b99e90117043c7124007664907259bd16d043bb031"
SMALL_SERVER = "9e71430948b06d63d810313343583e831c9838c8199a6bcc7f67d297ac295016"


def check(ok, message):
    if not ok:
        raise ValueError(message)


def recording(folder: str, name: str, *, mixed=False):
    path = REPORTS / folder / name
    summary = json.loads(path.with_name("Result.json").read_bytes())
    verified = verify_exchange.read(path)
    if name == "StudyRun.json":
        check(verified == verify_exchange.read(path.with_suffix(".zip")), "zip contents differ")
    raw = path.read_bytes()
    check(summary["sha256"] == hashlib.sha256(raw).hexdigest(), "export hash")
    check(summary["weightsSHA256"] == GGUF, "weight digest in summary")
    check("个人安排" not in raw.decode("utf-8"), "excluded study material")
    bundle = json.loads(raw)
    run, = bundle["runs"]
    workflow, = bundle["workflows"]
    nodes = workflow["nodes"]
    check(run["workflow"]["object"] == workflow["id"], "run to workflow")
    check([n["id"] for n in nodes] == [s["id"] for s in run["steps"]], "step binding")
    check({n["agentID"] for n in nodes if n["kind"] == "agent"} == {a["id"] for a in bundle["agents"]},
          "agent binding")
    check(run["state"] == "completed", "incomplete run")
    agents = {a["id"]: a["profile"] for a in bundle["agents"]}
    worker = {n["id"]: agents[n["agentID"]] for n in nodes if n["kind"] == "agent"}
    for node_id, profile in worker.items():
        small = mixed and node_id == nodes[3]["id"]
        check(profile["endpoint"] == f"http://127.0.0.1:{1235 if small else 1234}/v1"
              and profile["model"] == ("lifeos-qwen-0.6b" if small else "lifeos-qwen")
              and profile["provider"] == ("compatible" if small else "lmStudio"), "local destination or model")
    receipts = run["receipts"]
    check(len({r["id"] for r in receipts}) == len(receipts), "duplicate receipt")
    check(all(r["startedMS"] <= r["finishedMS"] and re.fullmatch("[a-f0-9]{64}", r["fingerprint"])
              for r in receipts), "timing or fingerprint")
    calls = [r for r in receipts if r["kind"] == "model" and r["state"] == "completed"]
    for receipt in receipts:
        if receipt["kind"] == "model":
            profile = worker[receipt["nodeID"]]
            check(receipt["name"] == profile["model"] and receipt["provider"] == profile["provider"],
                  "wrong node or model")
    check(all(r["external"] and r["outputBytes"] > 0
              and re.fullmatch("[a-f0-9]{64}", r["resultDigest"]) for r in calls), "missing response")
    usage = [r["usage"] for r in calls]
    check(usage == summary.get("modelUsage", summary.get("usage")), "usage differs from receipts")
    check(all(not u["estimated"] and u["inputTokens"] > 0 and u["outputTokens"] > 0 for u in usage),
          "expected measured tokens")
    records = [a["record"] for a in bundle["artifacts"]]
    by_id = {a["id"]: a for a in records}
    check(len(by_id) == len(records) == len(run["outputs"]), "output count")
    check({p["object"] for p in run["outputs"]} == set(by_id), "record outputs")
    check(Counter(s["output"]["object"] for s in run["steps"] if "output" in s) == Counter(by_id.keys()),
          "step outputs")
    for pin in run["outputs"]:
        record = by_id[pin["object"]]
        check(record["revision"] == pin["revision"] and record["library"] == pin["library"], "changed pin")
        fields = record["content"]["fields"]
        check(fields["runID"] == run["id"] and any(
            s["id"] == fields["stepID"] and s.get("output") == pin for s in run["steps"]), "artifact ownership")
    print(folder, len(calls), "completed model receipts,", sum(
        u["inputTokens"] + u["outputTokens"] for u in usage), "measured tokens,", len(records), "outputs")
    return run, summary, calls, by_id


def study(folder, *, mixed=False):
    run, result, calls, records = recording(folder, "StudyRun.json", mixed=mixed)
    check(result["run"] == run["id"] and result["attempts"] == run["attempt"] == 3, "attempts")
    check(len(records) == result["outputs"] == 7, "study artifact count")
    steps = run["steps"]
    check(result["statuses"] == [s["state"] for s in steps] ==
          ["completed"] * 4 + ["skipped"] + ["completed"] * 3, "branch states")
    audio, pdf, claim = run["inputs"]
    check("fragment" in audio and "fragment" in pdf and "fragment" not in claim, "selection")
    check(steps[2]["sources"] == [audio, claim] and steps[3]["sources"] == ([pdf] if mixed else [pdf, claim]), "worker scopes")
    receipts = run["receipts"]
    failed = [r for r in receipts if r["state"] != "completed"]
    check(len(failed) == result["offlineFailures"] == (1 if mixed else 2) and all(
        r["kind"] == "model" and r["state"] == "failed" and r["error"] == "offline"
        and "resultDigest" not in r for r in failed), "offline phase")
    tool, = [r for r in receipts if r["kind"] == "tool"]
    gate, = [r for r in receipts if r["kind"] == "human"]
    check(tool["name"] == "lifeos_search" and result["toolCalls"] == 1, "tool replay")
    check(Counter(r["nodeID"] for r in calls) == Counter(s["id"] for s in steps if s["kind"] == "agent"),
          "successful agent dispatches")
    if mixed:
        check(result["smallWeightsSHA256"] == SMALL_GGUF and result["serverSHA256"] == SMALL_SERVER, "mixed hashes")
        check(result["modelByCall"] == [{"provider": r["provider"], "model": r["name"]} for r in calls],
              "model order")
        check([r["provider"] for r in calls] == ["compatible", "lmStudio", "lmStudio"], "provider order")
        check(result["modelCalls"] == 3 and calls[0]["nodeID"] == steps[3]["id"]
              and failed[0]["nodeID"] == calls[1]["nodeID"] == steps[2]["id"]
              and calls[2]["nodeID"] == steps[6]["id"], "only retry failed node")
        check([r["attempt"] for r in calls] == [1, 2, 1], "attempt identity")
        first, retry = [failed[0], calls[0]], [calls[1]]
    else:
        check({r["nodeID"] for r in failed} == {r["nodeID"] for r in calls[:2]}, "retry different tasks")
        first, retry = failed, calls[:2]
    check(max(r["finishedMS"] for r in first) <= min(r["startedMS"] for r in retry), "retry ordering")
    parallel = first if mixed else retry
    check(max(r["startedMS"] for r in parallel) < min(r["finishedMS"] for r in parallel), "worker overlap")
    check(max(r["finishedMS"] for r in calls[:2]) <= gate["startedMS"] <=
          gate["finishedMS"] <= calls[2]["startedMS"], "review before report")
    selected = records[steps[-1]["output"]["object"]]["content"]
    check(json.loads(base64.b64decode(selected["payload"], validate=True))["items"] == run["inputs"], "selection")
    report = records[steps[-2]["output"]["object"]]["content"]
    check(report["links"][:3] == run["inputs"] and report["fields"]["facts"] == "unverified", "citation targets")
    index = json.loads(base64.b64decode(report["payload"], validate=True))
    check(index["version"] == 1, "finding index")
    model = []
    for entry in index["entries"]:
        fragment, = [f for f in report["fragments"] if f["id"] == entry["fragment"]]
        anchor = fragment["anchor"]["text"]
        start, size = 2 * anchor["utf16"], 2 * anchor["length"]
        exact = report["text"].encode("utf-16-le")[start:start + size].decode("utf-16-le")
        check(fragment["quote"] == exact, "UTF-16 quote")
        if entry["origin"] == "model":
            model.append([exact, entry["citations"]])
    check(result["modelFindings"] == model == [["先试两周", [1]], ["周三晚复习", [2]]], "model citation")


def model_tool():
    run, summary, calls, records = recording("ModelTool", "ModelToolRun.json")
    check(summary["templateSHA256"] == hashlib.sha256(
        (REPORTS.parents[1] / "Examples/Control/ModelTool.json").read_bytes()).hexdigest(), "model tool template")
    check(summary["serverSHA256"] == SMALL_SERVER and len(calls) == summary["modelCalls"] == 2, "service")
    node, = run["steps"]
    audio, = run["inputs"]
    check(node["kind"] == "agent" and node["sources"] == [audio] and "fragment" in audio, "one fragment")
    first, tool, last = run["receipts"]
    check(calls == [first, last] and tool["kind"] == "tool" and tool["name"] == "lifeos_read"
          and summary["toolCalls"] == 1 and summary["fixedToolSteps"] == 0, "model tools")
    check(all(r["nodeID"] == node["id"] and r["state"] == "completed" for r in run["receipts"])
          and first["finishedMS"] <= tool["startedMS"] <= tool["finishedMS"] <= last["startedMS"], "tool order")
    measured = '{"index":1,"kind":"audio","status":"exact","text":"先试两周"}'.encode()
    check(tool["resultDigest"] == summary["projectionSHA256"] == hashlib.sha256(measured).hexdigest()
          and tool["outputBytes"] == summary["toolOutputBytes"] == len(measured), "tool projection")
    check(all("costUSD" not in call["usage"] for call in calls), "unknown price")
    report = records[node["output"]["object"]]["content"]
    check(report["links"] == [audio] and report["fields"]["facts"] == "unverified", "evidence grant")
    entry, = [e for e in json.loads(base64.b64decode(report["payload"]))["entries"] if e["origin"] == "model"]
    fragment, = [f for f in report["fragments"] if f["id"] == entry["fragment"]]
    check([[fragment["quote"], entry["citations"]]] == summary["modelFindings"] == [["试行期限为两周", [1]]],
          "proposed finding")


def documents():
    run, result, calls, records = recording("Documents", "DocumentRun.json")
    check(len(calls) == result["modelCalls"] == 2, "document calls")
    steps = run["steps"]
    check(result["states"] == [s["state"] for s in steps] == ["completed"] * 4 + ["skipped"], "document route")
    check(not steps[3]["sources"] and steps[3]["lineage"] == run["inputs"], "document grant")
    first, mapped, branch, last = [records[s["output"]["object"]]["content"] for s in steps[:4]]
    check(json.loads(first["text"]) == {"excerpt": "周三晚复习"} and mapped["text"] == "周三晚复习", "excerpt")
    check(branch["text"] == "true" and last["text"] == result["title"] and
          last["text"].strip() == "## 周三晚复习", "title")
    for item, fmt in ((first, "json"), (last, "markdown")):
        check(item["fields"]["outputFormat"] == fmt and item["fields"]["facts"] == "unverified", "trust level")


if __name__ == "__main__":
    study("LMStudio")
    study("LlamaCpp")
    study("Mixed", mixed=True)
    documents()
    model_tool()

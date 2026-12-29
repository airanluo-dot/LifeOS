#!/usr/bin/env python3
"""Drive the shipped CLI across separate processes. A real model is strictly opt-in."""
from __future__ import annotations

import argparse
import base64
import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[1]
ENDPOINT = "http://127.0.0.1:1234/v1"
MODEL = "lifeos-qwen"
SMALL_MODEL = "lifeos-qwen-0.6b"
SMALL_ENDPOINT = "http://127.0.0.1:1235/v1"
WEIGHTS_SHA = "7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5"


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def sha(path):
    h = hashlib.sha256()
    with path.open("rb") as file:
        for block in iter(lambda: file.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def ref(item):
    link = f"lifeos://library/{item['library']}/object/{item['object']}?v=1&revision={item['revision']}"
    return link + ("&fragment=" + item["fragment"] if "fragment" in item else "")


def cli(*args, deny=None, trace=None):
    result = subprocess.run([BIN, *[str(a) for a in args]], capture_output=True, timeout=1860)
    if deny:
        require(result.returncode != 0, f"{args[1]} unexpectedly succeeded")
        require(deny.encode() in result.stderr, f"{args[1]} failed without {deny}")
        return
    if result.returncode:
        raise RuntimeError(f"{args[1]} failed with {result.stderr[-300:]!r}")
    if trace is not None:
        events = [json.loads(line) for line in result.stderr.splitlines() if line.startswith(b"{")]
        trace.extend(events)
    return json.loads(result.stdout)


def control(*args, **kw):
    return cli("control", *args, **kw)


@contextlib.contextmanager
def local_service(server, weights, temp, *, small=False):
    # No downloads, arbitrary endpoint, hub credentials or private input.
    port, alias, provider, endpoint = ((1235, SMALL_MODEL, "compatible", SMALL_ENDPOINT) if small
                                       else (1234, MODEL, "lmStudio", ENDPOINT))
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", port))
    stdout = (temp / "server.log").open("wb")
    exe = Path(server).resolve(strict=True)
    env = {"PATH": os.defpath, "HOME": str(temp), "LD_LIBRARY_PATH": str(exe.parent)}
    command = [str(exe), "-m", str(weights), "--host", "127.0.0.1", "--port", str(port),
               "--alias", alias, "--no-webui", "--no-slots", "-c", "8192", "-np", "1",
               "-t", "3", "-tb", "3", "--threads-http", "3", "--seed", "123", "--temp", "0",
               "--jinja", "--reasoning-budget", "0", "--chat-template-kwargs", '{"enable_thinking":false}']
    proc = subprocess.Popen(command, cwd=temp, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stdout, env=env)
    try:
        # Loading and repacking the 4B weights can exceed two minutes on shared CPUs.
        # This is startup only. Never extend the per-request or root task deadline.
        ready = time.monotonic() + 360
        while True:
            require(proc.poll() is None, "local server failed to start")
            require(time.monotonic() < ready, "local server took too long to start")
            connection = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
            try:
                connection.request("GET", "/health")
                reply = connection.getresponse()
                if reply.status == 200:
                    require(json.loads(reply.read(4096)) == {"status": "ok"}, "service health")
                    break
                require(reply.status == 503, "unexpected local service")
            except (OSError, http.client.HTTPException):
                pass
            finally:
                connection.close()
            time.sleep(.5)
        discovery = control("models", "list", provider, endpoint)
        found = control("models", "list", provider, endpoint, "--confirm", discovery["sha256"])
        require(found == [alias] and proc.poll() is None, "model discovery")
        print(f"Discovered {alias} on loopback", flush=True)
        yield
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=12)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
        stdout.close()


@contextlib.contextmanager
def lm_studio(lms, weights, evidence):
    """Opt-in isolated LM Studio instance. Never stop a server already running."""
    def launch(*args, read=False):
        proc = subprocess.run([str(lms), *args], stdin=subprocess.DEVNULL, capture_output=True, timeout=150)
        require(proc.returncode == 0, f"LM Studio command failed: {args[0]}")
        return json.loads(proc.stdout) if read else None

    active = launch("ps", "--json", read=True)
    require(len(active) == 1 and active[0].get("identifier") == MODEL, "load only the approved lifeos-qwen model")
    current = active[0]
    require(current["type"] == "llm" and current["sizeBytes"] == weights.stat().st_size
            and current["path"].split("/")[-1] == weights.name, "LM Studio model metadata mismatch")
    require(launch("server", "status", "--json", read=True).get("running") is False,
            "this test needs a separate idle LM Studio server")
    evidence["model"] = {key: current.get(key) for key in
                         ("identifier", "modelKey", "contextLength", "quantization", "engine", "parallel")}
    launch("server", "start", "--bind", "127.0.0.1", "--port", "1234")
    try:
        discovery = control("models", "list", "lmStudio", ENDPOINT)
        found = control("models", "list", "lmStudio", ENDPOINT, "--confirm", discovery["sha256"])
        require(MODEL in found, "LM Studio model discovery")
        print("Verified LM Studio discovery on the numeric loopback address.", flush=True)
        yield
    finally:
        launch("server", "stop")


def run_pass(db, run, live, trace, negative=False, *, also_small=False):
    review = control("preview", db, run["ref"])
    preview = review["preview"]
    sources = [item["text"] for item in preview["excerpts"]]
    require(sources == ["先试两周", "周三晚复习", "我决定每周三晚长期复习"], "exact reviewed selection")
    needs_search = run["value"]["steps"][0]["state"] != "completed"
    require(len(preview["requiredTools"]) == int(needs_search), "only grant tools still needed")
    cmd = ["run", db, run["ref"], "--review", review["sha256"], "--read", "--write"]
    if live:
        cmd += ["--loopback", ENDPOINT, "--stream"]
    if negative:
        control(*cmd, deny="approvalRequired")
        stale = cmd.copy()
        stale[4] = "0" * 64
        control(*stale, deny="stalePreview")
    for item in preview["requiredTools"]:
        cmd += ["--tool", item]
    if also_small:
        control(*cmd, deny="approvalRequired")
        cmd += ["--loopback", SMALL_ENDPOINT]
    if "gate" in preview:
        require(len(preview["gateValues"]) == 2, "gate must display both reviewers")
        control(*cmd, deny="approvalRequired")
        cmd += ["--gate", preview["gate"]["id"]]
    return control(*cmd, trace=trace)


def check_run(db, result, live, trace, output, evidence, *, mixed=False):
    run = result["value"]
    require(run["state"] == "completed", "run did not finish: " + str(run.get("error")))
    require([s["state"] for s in run["steps"]] == ["completed"] * 4 + ["skipped"] + ["completed"] * 3,
            "condition and children")
    attempts = [1, 1, 2, (1 if mixed else 2), 0, 1, 1, 1] if live else [1, 1, 1, 1, 0, 1, 1, 1]
    require([s["attempt"] for s in run["steps"]] == attempts, "no repeated successful work")
    tools = [r for r in run["receipts"] if r["kind"] == "tool"]
    require(len(tools) == 1 and tools[0]["state"] == "completed" and tools[0]["name"] == "lifeos_search", "tool receipt")
    require(len({r["id"] for r in run["receipts"]}) == len(run["receipts"]), "unique operation IDs")
    calls = [r for r in run["receipts"] if r["kind"] == "model" and r["state"] == "completed"]
    if live:
        require(len(calls) == 3, "expected three successful real calls")
        for step in (run["steps"][i] for i in (2, 3, 6)):
            call, = [r for r in calls if r["nodeID"] == step["id"]]
            local = mixed and step["id"] == run["steps"][3]["id"]
            expected = ("compatible", SMALL_MODEL) if local else ("lmStudio", MODEL)
            require((call["provider"], call["name"]) == expected and
                    call.get("usage", {}).get("outputTokens", 0) > 0, "real usage for the selected provider")
        require({r["id"] for r in calls}.issubset({e["call"] for e in trace if e["delta"]}), "streamed deltas")
    else:
        require(not calls, "comparison must not claim model usage")
    control("preview", db, result["ref"], deny="blocked")
    rounds = control("history", db, result["ref"])
    require(len(rounds) > len(run["receipts"]), "durable history")
    initial_usage = control("usage", db, rounds[-1]["ref"])
    final_usage = control("usage", db, result["ref"])
    require(initial_usage["models"] == [] and initial_usage["spend"]["toolCalls"] == 0, "historical spend")
    require(final_usage["runID"] == run["id"] and not final_usage["blockedByBudget"]
            and not final_usage["unresolved"] and final_usage["spend"]["toolCalls"] == 1, "final spend")
    require(sum(item["completed"] for item in final_usage["models"]) == (3 if live else 0), "model totals")
    require(any(r["value"]["state"] == "awaitingApproval" for r in rounds), "approval history")
    require(cli("check", db)["issueCount"] == 0, "library integrity")
    path = output / "StudyRun.json"
    control("export", db, result["ref"], path, "--include-outputs")
    package = json.loads(path.read_bytes())
    require(len(package["runs"]) == 1 and len(package["agents"]) == 3 and len(package["artifacts"]) == 7,
            "complete portable run")
    require("个人安排" not in path.read_text(), "private sentinel")
    artifact = next(item["record"] for item in package["artifacts"]
                    if item["record"]["id"] == run["steps"][6]["output"]["object"])
    report = artifact["content"]
    index = json.loads(base64.b64decode(report["payload"]))
    require(index["version"] == 1 and len(index["entries"]) > 0, "citation index")
    require(report["links"][:3] == run["inputs"], "pinned citations")
    evidence["modelFindings"] = []
    require(len(index["entries"]) == len(report["fragments"]), "each finding must have exactly one fragment")
    for finding, fragment in zip(index["entries"], report["fragments"]):
        require(finding["fragment"] == fragment["id"], "anchor identity")
        require(all(0 < n <= 3 for n in finding["citations"]), "citation range")
        if finding["origin"] == "model":
            require(all(n in (1, 2) for n in finding["citations"]), "claims cannot be model evidence")
            evidence["modelFindings"].append([fragment["quote"], finding["citations"]])
    require(bool(evidence["modelFindings"]) == live, "actual model labels")
    if live:
        require(report["fields"]["verbatimEvidence"] == "true", "strict evidence review")
        require(evidence["modelFindings"] == [["先试两周", [1]], ["周三晚复习", [2]]], "unaltered synthetic citations")
    for ext in ["yaml", "md", "csv", "zip"]:
        converted = output / f"StudyRun.{ext}"
        control("convert", path, converted)
        check = subprocess.run([sys.executable, "-B", ROOT / "Tools/verify_exchange.py", path, "--compare", converted],
                               capture_output=True, check=True)
        require(json.loads(check.stdout)["equivalent"], "independent exchange equality")
        require(control("inspect", converted)["bundle"] == package, "Swift round trip")
    alternate = output / "Copy"
    other = control("sample", alternate)
    replica = alternate / "LifeOS.sqlite"
    control("import", replica, output / "StudyRun.zip", "--confirm", sha(output / "StudyRun.zip"))
    require([item["ref"] for item in control("list", replica, "runs")] == [other["ref"]], "inert history")
    require(len(control("list", replica, "agents")) == 6, "copied workers")
    require(cli("check", replica)["issueCount"] == 0, "import integrity")
    evidence.update(run=run["id"], attempts=run["attempt"], history=len(rounds), toolCalls=len(tools),
                    outputs=len(run["outputs"]), statuses=[s["state"] for s in run["steps"]],
                    modes=["json", "yaml", "md", "csv", "zip"], sha256=sha(path),
                    modelUsage=[r["usage"] for r in calls], streamEvents=len(trace),
                    usageSummary=final_usage, cliSHA256=sha(BIN))


def drive(args, temp):
    executable = args.lms or args.server
    live = bool(executable)
    setup = ["sample", temp / "Study"]
    evidence = {"provider": "source"}
    if live:
        require(executable.is_absolute() and args.weights and args.weights.is_absolute(), "use absolute paths")
        require(sha(args.weights) == WEIGHTS_SHA, "use only the verified synthetic-test model")
        with socket.socket() as port:
            port.bind(("127.0.0.1", 1234))  # The first attempt must fail before connection.
        setup += ["--local", MODEL, ENDPOINT]
        if args.lms:
            setup += ["--qwen-no-think"]
            evidence["qwenNoThink"] = True
        evidence.update(provider="LM Studio loopback" if args.lms else "llama.cpp loopback",
                        weightsSHA256=WEIGHTS_SHA)
        if args.server:
            evidence.update(serverSHA256=sha(args.server))
    first = control(*setup)
    db = temp / "Study/LifeOS.sqlite"
    trace = []
    if live:
        failed = run_pass(db, first, True, trace, negative=True)
        require(failed["value"]["state"] == "waitingExternal", f"offline: {failed['value'].get('error')}")
        failures = [r for r in failed["value"]["receipts"] if r["kind"] == "model"]
        require(len(failures) == 2 and all(r.get("error") == "offline" and r["state"] == "failed" for r in failures),
                "known pre-connect failures")
        evidence["offlineFailures"] = len(failures)
        print("Offline checkpoint saved before server launch", flush=True)
        current = failed
        server = (lm_studio(args.lms, args.weights, evidence) if args.lms
                  else local_service(args.server, args.weights, temp))
    else:
        current = first
        server = contextlib.nullcontext()
    with server:
        gate = run_pass(db, current, live, trace, negative=not live)
        if live:
            require(current["value"]["outputs"] == gate["value"]["outputs"][:2], "checkpoint changed")
        require(gate["value"]["state"] == "awaitingApproval", "gate: " + str(gate["value"].get("error")))
        print("Two parallel branches finished. Human checkpoint re-opened in a fresh process.", flush=True)
        result = run_pass(db, gate, live, trace)
    check_run(db, result, live, trace, temp, evidence)
    if args.record:
        args.record.mkdir(mode=0o700)
        for ext in ["json", "yaml", "csv", "md", "zip"]:
            shutil.copyfile(temp / f"StudyRun.{ext}", args.record / f"StudyRun.{ext}")
        (args.record / "Result.json").write_text(json.dumps(evidence, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(evidence, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("executable", type=Path)
    engines = p.add_mutually_exclusive_group()
    engines.add_argument("--server", type=Path)
    engines.add_argument("--lms", type=Path, help="Opt in to a separate LM Studio instance with the HTTP server stopped")
    p.add_argument("--weights", type=Path)
    p.add_argument("--record", type=Path)
    opts = p.parse_args()
    BIN = opts.executable.resolve(strict=True)
    require(bool(opts.server or opts.lms) == bool(opts.weights), "specify exactly one server and its --weights")
    with tempfile.TemporaryDirectory(prefix="lifeos-control-") as scratch:
        drive(opts, Path(scratch))

#!/usr/bin/env python3
"""Offline acceptance of study-host and lifeos using fresh synthetic libraries.

An optional second CLI checks paged history against the original array.
No user library, model provider, credential, GitHub URL or network option is accepted.
"""
import argparse
from collections import Counter
from datetime import datetime, timezone
import errno
from hashlib import sha256
import json
import os
from pathlib import Path
import platform
import pty
import re
import selectors
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

ROOT = Path(__file__).resolve().parents[1]
VERIFIER = ROOT / "Tools" / "verify_exchange.py"
TOOL = "org_example_trial_count"
PROMPT = "输入 yes 批准，其他输入拒绝。".encode()


def digest(file):
    return sha256(file.read_bytes()).hexdigest()


def command(args, *, reject=None):
    result = subprocess.run(args, input=b"", capture_output=True, timeout=120)
    label = f"{Path(args[0]).name} {args[1]}"
    if reject is not None:
        assert result.returncode == 1 and not result.stdout, (label, result.returncode)
        assert result.stderr.decode().strip().startswith(reject), (label, reject)
        return None
    assert result.returncode == 0 and not result.stderr, (label, result.returncode)
    return result.stdout


def refuse_gate(host, target):
    """Accept installation and the offline task, then decline the human gate."""
    master, slave = pty.openpty()
    transcript = bytearray()
    answers = [b"yes\n", b"yes\n", b"no\n"]
    sent = 0
    try:
        with subprocess.Popen([host, "demo", target], stdin=slave,
                              stdout=subprocess.PIPE, stderr=slave) as child:
            os.close(slave)
            slave = None
            try:
                deadline = time.monotonic() + 120
                with selectors.DefaultSelector() as ready:
                    ready.register(master, selectors.EVENT_READ)
                    while True:
                        if time.monotonic() >= deadline:
                            raise TimeoutError("Interactive SDK approval")
                        if not ready.select(timeout=1):
                            if child.poll() is not None:
                                break
                            continue
                        try:
                            part = os.read(master, 16_384)
                        except OSError as error:
                            if error.errno == errno.EIO:
                                break  # Linux reports EIO on the last slave close.
                            raise
                        if not part:
                            break
                        transcript.extend(part)
                        assert len(transcript) <= 512_000
                        if transcript.count(PROMPT) > sent:
                            assert sent < len(answers)
                            os.write(master, answers[sent])
                            sent += 1
                assert sent == 3 and child.wait(timeout=10) == 1 and not child.stdout.read()
                text = transcript.decode().replace("\r", "")
                assert text.rstrip().endswith("declined")
                decoder = json.JSONDecoder()
                installation, initial, gate = [
                    decoder.raw_decode(text, match.start())[0] for match in re.finditer(r"(?m)^\{", text)
                ]
                assert installation["id"] == TOOL and installation["capability"] == "readSelection"
                assert initial["catalog"] and initial["historicalBindings"] == []
                assert [grant["tool"] for grant in initial["grants"]] == [TOOL]
                assert "catalog" not in gate and gate["grants"] == [] and gate["gateValues"]
                assert all(gate[key] == initial[key] for key in ("graph", "inputs", "agents"))
                archived = gate["historicalBindings"]
                assert len(archived) == 1 and json.loads(archived[0]["manifest"])["id"] == TOOL
                assert sha256(archived[0]["manifest"].encode()).hexdigest() == installation["sha256"]
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait()
    finally:
        if slave is not None:
            os.close(slave)
        os.close(master)
    assert not (target / "Study.zip").exists()
    return sent


def verify_paging(cli, database, versions):
    """A continuation must name the first unread version even when page size changes."""
    command_line = [cli, "control", "history", database]
    next_ref = versions[0]["ref"]
    lengths = []
    limits = [1, 12, 1000]
    start = 0
    for limit in limits:
        page = json.loads(command([*command_line, next_ref, "--limit", str(limit)]))
        expected = versions[start:start + limit]
        assert expected and page["items"] == expected
        lengths.append(len(expected))
        start += len(expected)
        next_ref = versions[start]["ref"] if start < len(versions) else None
        assert page.get("next") == next_ref
    assert next_ref is None and start == len(versions)

    # Legacy unpaged calls continue to start at the latest revision.
    assert json.loads(command([*command_line, versions[-1]["ref"]])) == versions
    for invalid in ("0", "1001"):
        command([*command_line, versions[0]["ref"], "--limit", invalid], reject="LifeOS: invalidRange")
    return {"cliSHA256": digest(cli), "limits": limits, "pageSizes": lengths,
            "matchedFullHistory": True, "rejectedLimits": 2}


def verify_host(cli, host, folder, history_cli):
    counts = Counter()

    def call(*words, reject=None):
        data = command([host, *words], reject=reject)
        counts["ok" if reject is None else "expectedRejections"] += 1
        return json.loads(data) if data else None

    def verify_file(path, reference=None):
        args = [sys.executable, "-B", VERIFIER, path]
        if reference:
            args.extend(["--compare", reference])
        result = json.loads(command(args))
        assert result["valid"]
        if reference:
            assert result["equivalent"] and result["changed"] == []
        counts["independentChecks"] += 1

    case = folder / "Study"
    database = case / "Study.sqlite"
    package = case / "Study.zip"
    demo = call("demo", case, "--approve-synthetic")
    assert demo.pop("zipSHA256") == digest(package)
    assert demo["state"] == "completed" and len(demo["steps"]) == 5
    assert all(step["state"] == "completed" and step["attempt"] == 1 for step in demo["steps"])
    assert demo["spend"]["toolCalls"] == 1 and demo["spend"]["modelCalls"] == 0
    history = demo["history"]
    assert demo["historyPages"] == (len(history) + 11) // 12 > 1
    assert len({entry["ref"] for entry in history}) == len(history)
    assert history[0]["state"] == "awaitingApproval" and history[-1]["state"] == "completed"
    assert any(entry["state"] == "awaitingApproval" and entry["receiptCount"] == 3 for entry in history)
    assert all(a["recordedMS"] <= b["recordedMS"] for a, b in zip(history, history[1:]))
    receipts = demo["receipts"]
    kinds = Counter(entry["kind"] for entry in receipts)
    assert kinds == {"comparison": 2, "tool": 1, "human": 1, "organization": 1}
    assert all(entry["state"] == "completed" and not entry["external"] for entry in receipts)
    assert call("inspect", case) == demo

    verify_file(package)
    summary = folder / "summary.json"
    call("export", case, summary)
    meta = json.loads(summary.read_bytes())
    assert len(meta["agents"]) == 2 and len(meta["tools"]) == len(meta["runs"]) == 1
    assert all(item["profile"]["provider"] == "source" for item in meta["agents"])
    assert not meta["artifacts"] and meta["workflows"][0]["budget"]["maxModelCalls"] == 0
    formats = ["json", "yaml", "md", "csv"]
    for ext in formats:
        path = folder / ("report." + ext)
        receipt = call("export", case, path, "--include-outputs")
        assert receipt["sha256"] == digest(path) and receipt["ref"] == demo["ref"]
        verify_file(path, package)
    report = json.loads((folder / "report.json").read_bytes())
    assert len(report["artifacts"]) == 5
    assert "个人安排，不参与复核" not in json.dumps(report, ensure_ascii=False)
    run = report["runs"][0]
    assert run["approvedTools"] == [] and run["attempt"] == 2
    assert run["steps"][-1]["sources"] == run["inputs"]
    assert run["toolBindings"] == report["tools"]

    # Inspect the same immutable archive and the database with a separate process.
    command([cli, "check", database])
    counts["cliInterop"] += 1
    inspected = json.loads(command([cli, "control", "inspect", package]))
    assert inspected["sha256"] == digest(package) and inspected["bundle"] == report
    counts["cliInterop"] += 1
    versions = json.loads(command([cli, "control", "history", database, demo["ref"]]))
    assert [item["ref"] for item in reversed(versions)] == [item["ref"] for item in history]
    grants = {name for row in versions for name in row["value"]["approvedTools"]}
    assert len(grants) == 1 and next(iter(grants)).endswith("/" + TOOL)
    for row in versions:
        value = row["value"]
        if value["attempt"] > 0:
            assert value["toolBindings"] == report["tools"]
        if value["attempt"] == 2:
            assert value["approvedTools"] == []
    counts["cliInterop"] += 1

    immutable = digest(package)
    call("demo", case, "--approve-synthetic", reject="createDirectory")
    call("export", case, package, reject="failed")
    assert immutable == digest(package)
    call("demo", folder / "NoTTY", reject="study-host demo")
    assert not (folder / "NoTTY").exists()
    call("export", case, folder / "attempt.exe", reject="study-host demo")
    refused = folder / "Decline"
    counts["interactivePrompts"] = refuse_gate(host, refused)
    counts["expectedRejections"] += 1
    cancelled = call("inspect", refused)
    assert cancelled["state"] == "cancelled" and len(cancelled["receipts"]) == 3
    assert all(item["kind"] in ("tool", "comparison") for item in cancelled["receipts"])
    summary = {
        "binarySHA256": digest(host), "cliSHA256": digest(cli), "fixture": "synthetic",
        "state": demo["state"], "agents": len(meta["agents"]), "steps": len(demo["steps"]),
        "receipts": dict(kinds), "checkpoints": len(history), "attempts": run["attempt"],
        "historyPages": demo["historyPages"],
        "formats": formats + ["zip"], "externalCalls": sum(entry["external"] for entry in receipts),
        "declinedGate": "cancelled before organization", "tests": dict(counts),
    }
    if history_cli:
        summary["pagedHistory"] = verify_paging(history_cli, database, versions)
    return package, inspected, summary


def verify_import(cli, host, folder, package, inspected):
    """Import the verified archive into a separate library. No grants transfer."""
    counts = Counter()

    def control(*args, refuse=None):
        raw = command([cli, "control", *args], reject=("LifeOS: " + refuse) if refuse else None)
        counts["refused" if refuse else "ok"] += 1
        return json.loads(raw) if raw else None

    version = command([cli, "--version"]).decode().strip()
    assert version == "LifeOS 0.3.0"
    counts["ok"] += 1
    target = folder / "Recipient"
    control("sample", target)
    db = target / "LifeOS.sqlite"
    base_tools = control("tools", "list", db)
    base_runs = control("list", db, "runs")
    base_agents = control("list", db, "agents")
    file_hash = inspected["sha256"]
    assert digest(package) == file_hash
    control("import", db, package, "--confirm", "0" * 64, refuse="stalePreview")
    assert control("list", db, "agents") == base_agents
    imported = control("import", db, package, "--confirm", file_hash)
    assert len(imported["agents"]) == 2 and len(imported["workflows"]) == 1
    assert control("list", db, "runs") == base_runs
    assert control("tools", "list", db) == base_tools

    source_ids = {agent["id"] for agent in inspected["bundle"]["agents"]}
    existing = {row["value"]["id"] for row in base_agents}
    all_agents = control("list", db, "agents")
    agents = [row["value"] for row in all_agents if row["value"]["id"] not in existing]
    assert len(agents) == 2
    for agent in agents:
        assert not agent["enabled"] and agent["allowed"] == agent["memory"] == []
        assert agent["id"] not in source_ids
    all_workflows = control("list", db, "workflows")
    workflows = [row for row in all_workflows if row["value"]["name"] == "试行计划"]
    assert len(workflows) == 1
    assert workflows[0]["value"]["id"] != inspected["bundle"]["workflows"][0]["id"]
    calls = {node["agentID"] for node in workflows[0]["value"]["nodes"] if node.get("agentID")}
    assert calls == {agent["id"] for agent in agents}
    control("request", db, workflows[0]["ref"], refuse="revoked")

    review = control("tools", "inspect", db, package)
    assert review["action"] == "tools.install" and review["preview"]["required"] == ["readSelection"]
    assert review["preview"]["proposed"]["id"] == TOOL
    assert review["preview"]["fileSHA256"] == file_hash and review["sha256"] != file_hash
    install = ["tools", "install", db, package]
    control(*install, "--allow", "readSelection", "--confirm", file_hash, refuse="stalePreview")
    control(*install, "--confirm", review["sha256"], refuse="permissionDenied")
    assert control("tools", "list", db) == base_tools
    control(*install, "--allow", "readSelection", "--confirm", review["sha256"])
    activated = {item["id"] for item in control("tools", "list", db) if not item["builtin"] and item["enabled"]}
    assert activated == {TOOL}
    assert control("list", db, "agents") == all_agents
    assert control("list", db, "workflows") == all_workflows
    control("request", db, workflows[0]["ref"], refuse="revoked")
    assert control("list", db, "runs") == base_runs
    command([cli, "check", db])
    counts["ok"] += 1
    return {
        "fixture": "two isolated synthetic libraries", "version": version, "cliSHA256": digest(cli),
        "hostSHA256": digest(host), "profile": "source", "reboundWorkflows": len(workflows),
        "disabledAgents": len(agents), "newRuns": 0, "autoInstalledTools": 0,
        "approvedExtensions": len(activated), "externalCalls": 0, "tests": dict(counts),
    }


def write_reports(directory, cli, host, result, imported):
    files = [Path(__file__).resolve(), VERIFIER, ROOT / "Examples/ControlSDK/Package.swift",
             *sorted((ROOT / "Examples/ControlSDK/Sources").rglob("*.swift"))]
    swift = shutil.which("swift")
    version = command([swift, "--version"]).decode().strip() if swift else "Swift toolchain unavailable"
    paging = result.get("pagedHistory")
    options = " --history-cli HISTORY_CLI" if paging else ""
    details = [
        datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        f"{platform.system()} {platform.machine()}",
        version, "Python " + platform.python_version(), imported["version"],
        f"python3 -B Tools/test_control_sdk.py LIFEOS STUDY_HOST{options} --report NEW_DIRECTORY",
        "Synthetic libraries only. The host and import checks used the same CLI and host.",
        "No model inference, macOS interface, Keychain or network service was tested here.",
        command([host, "--help"]).decode().strip(),
        digest(cli) + "  lifeos", digest(host) + "  study-host",
        *([paging["cliSHA256"] + "  lifeos (additional paged history check)"] if paging else []),
        *[digest(file) + "  " + str(file.relative_to(ROOT)) for file in files],
    ]
    directory.mkdir(mode=0o700)
    (directory / "Environment.txt").write_text("\n".join(details) + "\n", encoding="utf-8")
    for name, data in (("Result", result), ("Import", imported)):
        (directory / (name + ".json")).write_text(json.dumps(data, sort_keys=True, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lifeos", type=Path)
    parser.add_argument("study_host", type=Path)
    parser.add_argument("--history-cli", type=Path, help="Also check history --limit using this lifeos binary.")
    parser.add_argument("--report", type=Path, metavar="NEW_DIRECTORY", help="Save sanitized test summaries.")
    args = parser.parse_args()
    if not __debug__:
        parser.error("Assertions must be enabled.")
    if args.report and args.report.exists():
        parser.error("Use a new report directory.")
    cli = args.lifeos.resolve(strict=True)
    host = args.study_host.resolve(strict=True)
    history_cli = args.history_cli.resolve(strict=True) if args.history_cli else None
    with TemporaryDirectory(prefix="LifeOS-SDK-") as temporary:
        folder = Path(temporary)
        package, inspected, result = verify_host(cli, host, folder, history_cli)
        imported = verify_import(cli, host, folder, package, inspected)
    if args.report:
        write_reports(args.report, cli, host, result, imported)
    print(json.dumps({"host": result, "import": imported}, sort_keys=True))

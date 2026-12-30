#!/usr/bin/env python3
"""Measure a real CPU-only workflow and immutable history on synthetic data."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import tempfile
import time
import uuid

import test_control as lab
from test_control import control, require
import verify_exchange


def graph(count: int, parallel: int):
    # The input is a single fixed PDF region from the sample, not a file argument.
    bundle = json.loads((lab.ROOT / "Examples/Control/Study.json").read_bytes())
    workflow, = bundle["workflows"]
    del bundle["agents"][:], bundle["tools"][:]
    template = next(n for n in workflow["nodes"] if n["kind"] == "map")
    template.pop("parentID", None)
    nodes, edges = [], []
    lanes = min(parallel, count)
    for i in range(count):
        node = dict(template, id=str(uuid.uuid4()).upper(), name=f"Synthetic {i+1}",
                    x=180*(i//lanes), y=104*(i % lanes), inputIndices=[1])
        # Independent lanes share a root budget. Edges deliberately pass
        # no new material, so output size is constant across the experiment.
        if i >= lanes:
            previous = nodes[i - lanes]
            edges.append(dict(id=str(uuid.uuid4()).upper(), route="always", mapping="orderOnly",
                              to=node["id"], **{"from": previous["id"]}))
        nodes.append(node)
    workflow.update(name=f"Synthetic · {count}", nodes=nodes, edges=edges)
    workflow["budget"].update(maxToolCalls=0, maxModelCalls=0, maxTokens=0, maxCostUSD=0, parallelism=lanes)
    return bundle


def exercise(folder: Path, count: int, parallel: int):
    start = time.monotonic()
    original = control("sample", folder / "Sample")["value"]
    db = folder / "Sample/LifeOS.sqlite"
    path = folder / "Work.json"
    path.write_text(json.dumps(graph(count, parallel), ensure_ascii=False), encoding="utf-8")
    flow, = control("import", db, path, "--confirm", lab.sha(path))["workflows"]
    record = control("request", db, lab.ref(flow), lab.ref(original["inputs"][1]))
    review = control("preview", db, record["ref"])
    require(not review["preview"]["offeredTools"], "unexpected tools")
    begin = time.monotonic()
    result = control("run", db, record["ref"], "--review", review["sha256"], "--read", "--write")
    finish = time.monotonic()
    run = result["value"]
    if run["state"] != "completed":
        raise RuntimeError(f"incomplete: {run['state']} {run.get('error')} after {len(run['outputs'])} outputs")
    require(len(run["outputs"]) == len(run["receipts"]) == len(run["steps"]) == count, "step count")
    require(all(r["kind"] == "transform" and r["state"] == "completed" and not r["external"]
                for r in run["receipts"]), "unexpected side effect")
    head = control("history", db, result["ref"], "--limit", "12")
    first = time.monotonic()
    require(head["items"][0]["ref"] == result["ref"] and 1 <= len(head["items"]) <= 12, "history anchor")
    if count >= 4:
        require(len(head["items"]) == 12 and head.get("next"), "page not bounded")
        rest = control("history", db, head["next"], "--limit", "1")
        require(rest["items"][0]["ref"] == head["next"], "history continuation")
    output = folder / "Run.zip"
    control("export", db, result["ref"], output, "--include-outputs")
    read = verify_exchange.read(output)
    require(len(read["artifacts"]) == count and all(
        a["record"]["content"]["text"] == "1" for a in read["artifacts"]), "portable outputs")
    exported = time.monotonic()
    require(lab.cli("check", db)["issueCount"] == 0, "library integrity")
    verified = time.monotonic()
    return dict(nodes=count, concurrencyLimit=min(count, parallel), outputs=len(run["outputs"]),
                modelCalls=0, toolCalls=0, pageCount=len(head["items"]), integrityIssues=0,
                sqliteBytes=db.stat().st_size, zipBytes=output.stat().st_size,
                seconds={k: round(v, 4) for k, v in dict(setup=begin-start, execute=finish-begin,
                    firstPage=first-finish, continuationAndArchive=exported-first, integrity=verified-exported).items()})


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--nodes", type=int, default=24)
    parser.add_argument("--parallel", type=int, default=4)
    args = parser.parse_args()
    require(1 <= args.nodes <= 128 and 1 <= args.parallel <= 8, "bounds")
    lab.BIN = args.executable.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="LifeOS-Control-Scale-") as work:
        summary = exercise(Path(work), args.nodes, args.parallel)
        print(json.dumps({"fixture": "synthetic", "cliSHA256": lab.sha(lab.BIN), **summary}))

#!/usr/bin/env python3
"""Cross-version A–G and Control Center acceptance on a disposable 0.2.0 library."""
import argparse
import json
from pathlib import Path
import sqlite3
import subprocess
import tempfile

import test_control as lab
from test_control import cli, control, require, ref, sha
import verify


def schema(db):
    with sqlite3.connect(db.as_uri() + "?mode=ro", uri=True) as connection:
        return connection.execute("PRAGMA user_version").fetchone()[0]


def exercise(old, root):
    fixture = root / "Original"
    old_result = subprocess.run([old, "sample", fixture], check=True, capture_output=True, timeout=150)
    summary = json.loads(old_result.stdout)
    require(summary["externalCalls"] == "0", "unexpected old external request")
    db = fixture / "Library.sqlite"
    previous = fixture / "Study.lifeos"
    counts, baseline = verify.inspect(previous)
    require(counts["versions"] == int(summary["versions"]) and counts["originals"] == 2, "unexpected old sample")
    require(schema(db) == 3, "wrong initial SQLite version")
    require(cli("check", db)["issueCount"] == 0, "upgraded library integrity")
    require(not control("list", db, "runs"), "converted a 0.2 review into a workflow")
    before = root / "ReadOnly.lifeos"
    cli("export", db, before)
    require(verify.verify(previous, before)["equivalent"], "opening old data changed contents")

    pins = next(row for row in baseline["records"].values() if row["kind"] == "selection")["content"]["links"]
    require([ref(p) for p in pins[:2]] == [summary["second"], summary["pdf"]], "legacy region changed")
    for key in ("second", "pdf", "decision", "report"):
        url = summary[key]
        parsed = cli("reference", url)
        require(ref(parsed) == url and baseline["records"][parsed["revision"]]["id"] == parsed["object"],
                "legacy protocol mismatch")
    # The same audio has been revised since this quote was saved.
    audio = [row for row in baseline["records"].values() if row["kind"] == "audio"]
    require(len(audio) == 2 and audio[1]["previous"] == pins[0]["revision"], "missing audio correction")
    secret = next(row for row in baseline["records"].values() if row["space"] == "restricted")
    denied = ref(dict(library=secret["library"], object=secret["id"], revision=secret["revision"]))
    definition = lab.ROOT / "Examples/Control/Study.json"
    installed = control("import", db, definition, "--confirm", sha(definition))
    flow = ref(installed["workflows"][0])
    rejection = subprocess.run([lab.BIN, "control", "request", db, flow, ref(pins[0]), denied, ref(pins[2])],
                               capture_output=True, timeout=30)
    require(rejection.returncode == 1 and not rejection.stdout and b"LifeOS: " in rejection.stderr and
            secret["content"]["title"].encode() not in rejection.stderr and
            not control("list", db, "runs"), "private source accepted or leaked")
    run = control("request", db, flow, *map(ref, pins))
    trace = []
    gate = lab.run_pass(db, run, False, trace, negative=True)
    require(gate["value"]["state"] == "awaitingApproval", "human decision")
    complete = lab.run_pass(db, gate, False, trace)
    output = {}
    lab.check_run(db, complete, False, trace, root, output)
    require(complete["value"]["inputs"] == pins, "historical citation redirected")
    after = root / "Extended.lifeos"
    cli("export", db, after)
    inventory, augmented = verify.inspect(after)
    require(augmented["library"] == baseline["library"], "changed library identity")
    # Import appends the exact reviewed workflow as a new restricted original.
    require(augmented["originals"] == {**baseline["originals"], sha(definition): definition.stat().st_size},
            "originals or imported definition changed")
    history, = [r for r in augmented["records"].values() if r["kind"] == "org.lifeos.control.history"]
    require(history["space"] == "restricted" and history["content"]["original"] == sha(definition),
            "unprotected definition source")
    require(augmented["order"][:counts["versions"]] == baseline["order"], "revision order changed")
    for key in ("records", "receipts"):
        require(all(augmented[key][ident] == row for ident, row in baseline[key].items()), "legacy history changed")
    copy = root / "Recovered.sqlite"
    require(cli("restore", after, copy)["issueCount"] == 0, "restoration integrity")
    require(schema(db) == schema(copy) == 3, "SQLite migration")
    require(control("show", copy, complete["ref"]) == complete, "completed run changed after restore")
    final = root / "AfterRestore.lifeos"
    cli("export", copy, final)
    require(verify.verify(after, final, bounded=True)["equivalent"], "new data did not round-trip")
    return dict(fixture="synthetic", sourceSHA256=sha(old), cliSHA256=sha(lab.BIN), original=counts,
                extended=inventory, userVersion=3, protocolRoundTrips=4, preservedVersions=counts["versions"],
                preservedReceipts=counts["receipts"], preservedOriginalBytes=counts["bytes"],
                oldPinnedInputs=len(pins), restrictedRefusals=1, externalCalls=0, outputs=output["outputs"],
                history=output["history"], restoredDifferences=0, integrityIssues=0)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("previous", type=Path, help="Trusted CLI built from the 0.2.0 foundation")
    parser.add_argument("current", type=Path, help="CLI built from the 0.3.0 tree")
    args = parser.parse_args()
    lab.BIN = args.current.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="LifeOS-Upgrade-") as directory:
        print(json.dumps(exercise(args.previous.resolve(strict=True), Path(directory))))

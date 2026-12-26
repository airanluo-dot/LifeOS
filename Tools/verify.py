#!/usr/bin/env python3
"""Read-only LifeOS v1 verifier and structural diff. Requires Python 3.10+, no app or SQLite."""
import argparse
import base64
import hashlib
import json
import math
import os
import re
import stat
import sys
from pathlib import Path
from uuid import UUID

SHA = re.compile("[0-9a-f]{64}")
MIB = 1024 * 1024


class Invalid(ValueError):
    pass


def require(value, code):
    if not value:
        raise Invalid(code)


def unique(pairs):
    result = {}
    for k, value in pairs:
        require(k not in result, "duplicate-json-key")
        result[k] = value
    return result


def parse(data):
    def reject(_):
        raise Invalid("non-finite-number")
    return json.loads(data.decode("utf-8"), object_pairs_hook=unique, parse_constant=reject)


def identifier(value):
    require(isinstance(value, str) and str(UUID(value)).upper() == value, "invalid-uuid")
    return value


def checked_file(folder, name, cap, expected=None, retain=True):
    # All names are either literals or validated hexadecimal digests with fixed suffixes.
    fd = os.open(folder / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_size <= cap, "invalid-file")
        digest = hashlib.sha256()
        data = bytearray()
        n = 0
        while chunk := f.read(MIB):
            n += len(chunk)
            require(n <= cap, "file-too-large")
            digest.update(chunk)
            if retain:
                data.extend(chunk)
        require(n == info.st_size and (expected is None or digest.hexdigest() == expected), "file-integrity")
        return data if retain else n


def lines(folder, hashes):
    require(isinstance(hashes, list), "invalid-chunk-table")
    for key in hashes:
        require(SHA.fullmatch(key), "invalid-chunk-hash")
        buf = checked_file(folder, key + ".jsonl", 32*MIB + 1, key)
        require(buf.endswith(b"\n"), "truncated-jsonl")
        for line in buf[:-1].split(b"\n"):
            yield parse(line)


def validate_anchor(fragment, content):
    identifier(fragment["id"])
    quote = fragment["quote"]
    require(isinstance(quote, str) and quote and len(fragment["anchor"]) == 1, "fragment-shape")
    kind, a = next(iter(fragment["anchor"].items()))
    if kind == "media":
        require(a["track"] and 0 <= a["startMS"] < a["endMS"], "media-interval")
    elif kind == "pdf":
        require(a["page"] >= 1 and a["rotation"] in [0, 90, 180, 270], "page")
        for axis, length in (("x", "width"), ("y", "height")):
            require(a[axis] >= 0 and a[length] > 0 and a[axis] + a[length] <= 1.000000001, "region")
    elif kind == "text":
        identifier(a["block"])
        raw = content["text"].encode("utf-16-le")
        start, end = 2*a["utf16"], 2*(a["utf16"]+a["length"])
        require(0 <= start < end <= len(raw) and raw[start:end].decode("utf-16-le") == quote, "quote")
        require(raw[:start].decode("utf-16-le").endswith(a["prefix"]) and
                raw[end:].decode("utf-16-le").startswith(a["suffix"]), "context")
    elif kind == "web":
        require(a["url"].lower().startswith(("http://", "https://")) and
                ("snapshot" not in a or a["snapshot"] == content.get("original")), "web-snapshot")
    elif kind == "record":
        require(a["container"] and a["key"] and a["field"], "record")
    elif kind == "node":
        identifier(a["id"])
    else:
        raise Invalid("unknown-anchor")


def keys(obj, allowed):
    require(isinstance(obj, dict) and not set(obj).difference(allowed.split()), "unknown-core-field")


def inspect(folder):
    m = parse(checked_file(folder, "manifest.json", 64*MIB))
    require(m["format"] == "org.lifeos.archive" and m["version"] == 1, "unsupported-version")
    keys(m, "format version library partial versions records receipts originals")
    require(type(m["partial"]) is bool, "invalid-partial-marker")
    library = identifier(m["library"])
    for key, count in m["originals"].items():
        require(SHA.fullmatch(key) and type(count) is int and 0 <= count <= 256*MIB, "invalid-original")
        size = checked_file(folder, key + ".bin", count, key, retain=False)
        require(size == count, "size-mismatch")
    records, heads, fragments, files = {}, {}, {}, set()
    total_links = 0

    def check_ref(ref):
        keys(ref, "library object revision fragment")
        require(ref["library"] == library, "library-mismatch")
        version = identifier(ref["revision"])
        require(version in records and records[version]["id"] == ref["object"], "wrong-target")
        if "fragment" in ref:
            require(ref["fragment"] in fragments[version], "fragment-mismatch")

    for r in lines(folder, m["records"]):
        keys(r, "library id kind space schema content revision previous author reason recordedMS")
        require(type(r["recordedMS"]) is int and re.fullmatch(r"[a-zA-Z0-9_.-]{1,160}",r["kind"]),"recorded-time-or-kind")
        obj, rev = identifier(r["id"]), identifier(r["revision"])
        require(rev not in records and r["library"] == library, "duplicate-or-foreign-revision")
        require(r["author"] and r["reason"] and r["schema"] > 0 and
                r["space"] in ("personal", "work", "study", "restricted"), "metadata")
        require(r.get("previous") == heads.get(obj), "history-chain")
        if obj in heads:
            prior = records[heads[obj]]
            require(prior["space"] == r["space"] and prior["kind"] == r["kind"] and
                    prior["schema"] <= r["schema"] and prior["recordedMS"] <= r["recordedMS"], "history-invariant")
        c = r["content"]
        keys(c, "title text fragments links edge fields payload original occurredMS timeZone validFromMS validUntilMS knownMS precision uncertaintyMS")
        for field in ("occurredMS", "knownMS", "validFromMS", "validUntilMS", "uncertaintyMS"):
            if field in c:
                require(type(c[field]) is int and -(1<<63) <= c[field] < 1<<63, "invalid-time")
        require(c.get("validFromMS", -(1<<63)) <= c.get("validUntilMS", (1<<63)-1) and c.get("uncertaintyMS", 0) >= 0, "invalid-interval")
        require(c["title"].strip() and isinstance(c["fields"], dict) and isinstance(c["text"], str), "content")
        if "payload" in c:
            base64.b64decode(c["payload"], validate=True)
        if "original" in c:
            files.add(c["original"])
        ids = set()
        for fragment in c["fragments"]:
            validate_anchor(fragment, c)
            require(fragment["id"] not in ids, "duplicate-fragment")
            ids.add(fragment["id"])
        if r["kind"] == "selection" and c["fields"].get("selection") == "1":
            snapshot = parse(base64.b64decode(c["payload"], validate=True))
            require(snapshot["items"] == c["links"], "selection-order")
            for excluded in snapshot["excluded"]:
                check_ref(excluded)
            all_refs = snapshot["items"] + snapshot["excluded"]
            require(len(set(json.dumps(v, sort_keys=True) for v in all_refs)) == len(all_refs), "selection-duplicate")
        for ref in c["links"]:
            check_ref(ref)
            total_links += 1
        require((r["kind"] == "relation") == ("edge" in c), "relation-shape")
        if "edge" in c:
            require(c["edge"]["kind"] and c["edge"]["status"], "edge-kind")
            check_ref(c["edge"]["from"])
            check_ref(c["edge"]["to"])
            total_links += 2
        records[rev], heads[obj], fragments[rev] = r, rev, ids
    require(files == set(m["originals"]) and len(records) == m["versions"], "inventory")
    receipts = {}
    receipted = set()
    for receipt in lines(folder, m["receipts"]):
        keys(receipt, "id fingerprint versions")
        request = identifier(receipt["id"])
        require(request not in receipts and SHA.fullmatch(receipt["fingerprint"]) and receipt["versions"], "receipt")
        for ref in receipt["versions"]:
            check_ref(ref)
            require("fragment" not in ref and ref["revision"] not in receipted, "receipt-coverage")
            receipted.add(ref["revision"])
        receipts[request] = receipt

    require(m["partial"] or receipted == set(records), "receipt-incomplete")
    inventory = {"objects":len(heads), "versions":len(records), "receipts":len(receipts), "links":total_links,
                 "fragments":sum(map(len,fragments.values())), "originals":len(files),
                 "bytes":sum(m["originals"].values())}
    model = {"library":library, "version":m["version"], "partial":m["partial"], "originals":m["originals"],
             "records":records, "order":list(records), "receipts":receipts}
    return inventory, model


def differences(left, right, path=""):
    if type(left) != type(right):
        yield path
    elif isinstance(left, dict):
        for k in sorted(set(left) | set(right)):
            # Avoid printing values or arbitrary user field names in machine-readable diagnostics.
            safe = k if "/fields" not in path else hashlib.sha256(k.encode()).hexdigest()[:16]
            where = path + "/" + safe
            if k not in left or k not in right:
                yield where
            else:
                yield from differences(left[k], right[k], where)
    elif isinstance(left, list):
        if len(left) != len(right):
            yield path + "/length"
        for i, (a,b) in enumerate(zip(left,right)):
            yield from differences(a, b, path + "/" + str(i))
    elif left != right or (isinstance(left, float) and not math.isfinite(left)):
        yield path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive",type=Path)
    parser.add_argument("--compare",type=Path)
    args = parser.parse_args()
    try:
        inventory, model = inspect(args.archive)
        result = {"valid": True, "inventory":inventory}
        if args.compare:
            _, second = inspect(args.compare)
            delta = list(differences(model, second))
            result.update({"equivalent":not delta,"differenceCount":len(delta),"differences":delta[:1000]})
        print(json.dumps(result,indent=2))
        return 0 if result.get("equivalent", True) else 2
    except (ValueError, KeyError, IndexError, AttributeError, TypeError, RecursionError, OverflowError, OSError) as e:
        print(json.dumps({"valid":False,"error":str(e) if isinstance(e,Invalid) else type(e).__name__}))
        return 1


if __name__ == "__main__":
    sys.exit(main())

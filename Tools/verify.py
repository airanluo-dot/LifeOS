#!/usr/bin/env python3
"""Read-only LifeOS v1 verifier and structural diff. Python 3.10+, no LifeOS installation."""
import argparse
import base64
import hashlib
import heapq
import json
import math
import os
import re
import stat
import struct
import sys
import tempfile
import unicodedata
from contextlib import ExitStack, closing
from functools import lru_cache
from pathlib import Path
from urllib.parse import urlsplit
from uuid import UUID

MIB = 1024 * 1024
MAX_I64 = (1 << 63) - 1
SHA = re.compile("[0-9a-f]{64}")
UUID_TEXT = re.compile("[0-9A-F]{8}-(?:[0-9A-F]{4}-){3}[0-9A-F]{12}")
KIND = re.compile("[a-zA-Z0-9_.-]{1,160}")
LOCATION = struct.Struct(">III32s")  # manifest chunk index, byte offset, length, SHA-256
SPACES = ("personal", "study", "work", "restricted")
NONMEMBERS = ("relation", "approval", "org.lifeos.origin-map", "org.lifeos.erasure")


class Invalid(ValueError):
    pass


def require(value, code):
    if not value:
        raise Invalid(code)


def unique(pairs):
    result = {}
    for k, value in pairs:
        if k in result:
            raise Invalid("duplicate-json-key")
        result[k] = value
    return result


def reject_number(_):
    raise Invalid("non-finite-number")


def finite_number(token):
    value = float(token)
    require(math.isfinite(value), "non-finite-number")
    return value


def integer(token):
    require(len(token) <= 20, "integer-out-of-range")
    n = int(token)
    require(-(1 << 63) <= n <= MAX_I64, "integer-out-of-range")
    return n


DECODER = json.JSONDecoder(object_pairs_hook=unique, parse_int=integer,
                           parse_float=finite_number, parse_constant=reject_number)


def parse(data):
    return DECODER.decode(data.decode("utf-8"))


def identifier(value):
    require(isinstance(value, str) and UUID_TEXT.fullmatch(value), "invalid-uuid")
    return value


def binary(value):
    # All callers validate the canonical UUID spelling before conversion.
    return bytes.fromhex(value.replace("-", ""))


def regular_file(folder, name, cap):
    # Names are constants or validated hexadecimal digests with a fixed suffix.
    fd = os.open(folder / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    f = os.fdopen(fd, "rb")
    try:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and 0 <= info.st_size <= cap, "invalid-file")
        return f, info.st_size
    except BaseException:
        f.close()
        raise


def checked_file(folder, name, cap, expected=None, retain=True):
    f, size = regular_file(folder, name, cap)
    with f:
        digest = hashlib.sha256()
        data = bytearray()
        count = 0
        while chunk := f.read(MIB):
            count += len(chunk)
            require(count <= cap, "file-too-large")
            digest.update(chunk)
            if retain:
                data.extend(chunk)
        require(count == size and (expected is None or digest.hexdigest() == expected), "file-integrity")
        return data if retain else count


def lines(folder, hashes):
    """Verify a chunk before decoding it. Keep only one chunk and the current row."""
    require(isinstance(hashes, list), "invalid-chunk-table")
    for number, key in enumerate(hashes):
        require(isinstance(key, str) and SHA.fullmatch(key), "invalid-chunk-hash")
        buf = checked_file(folder, key + ".jsonl", 32 * MIB + 1, key)
        require(buf.endswith(b"\n"), "truncated-jsonl")
        start = 0
        while start < len(buf):
            end = buf.find(b"\n", start)
            require(end > start, "empty-jsonl-line")
            line = buf[start:end]
            yield parse(line), (number, start, line)
            start = end + 1
        del buf


@lru_cache(maxsize=32)
def names(allowed):
    return frozenset(allowed.split())


def keys(obj, allowed):
    require(isinstance(obj, dict) and obj.keys() <= names(allowed), "unknown-core-field")


def valid_string(value):
    # JSON escape sequences can encode isolated UTF-16 surrogates.
    if not isinstance(value, str):
        return False
    if not value.isascii():
        value.encode("utf-8")
    return True


def nonempty(value):
    return valid_string(value) and bool(value)


def check_text_boundary(raw, offset):
    """Reject common split clusters. Python 3.10 does not expose full UAX #29 segmentation."""
    if offset == 0 or offset == len(raw):
        return
    # The outer edge of this small window may bisect a surrogate pair. The quote itself
    # was already matched byte for byte against a well-formed Unicode string.
    before = raw[max(0, offset - 4):offset].decode("utf-16-le", "surrogatepass")[-1]
    after = raw[offset:offset + 4].decode("utf-16-le", "surrogatepass")[0]
    require((before, after) != ("\r", "\n"), "text-boundary")
    if unicodedata.category(before) not in ("Cc", "Cf", "Zl", "Zp"):
        require(unicodedata.category(after) not in ("Mn", "Me") and after not in ("\u200c", "\u200d")
                and not 0x1F3FB <= ord(after) <= 0x1F3FF, "text-boundary")


def validate_anchor(fragment, content, utf16):
    keys(fragment, "id quote anchor")
    identifier(fragment["id"])
    quote, anchor = fragment["quote"], fragment["anchor"]
    require(nonempty(quote) and isinstance(anchor, dict) and len(anchor) == 1, "fragment-shape")
    kind, a = next(iter(anchor.items()))
    if kind == "media":
        keys(a, "track startMS endMS")
        require(nonempty(a["track"]) and type(a["startMS"]) is int and type(a["endMS"]) is int
                and 0 <= a["startMS"] < a["endMS"], "media-interval")
    elif kind == "pdf":
        keys(a, "page rotation x width y height")
        require(type(a["page"]) is int and a["page"] >= 1 and type(a["rotation"]) is int
                and a["rotation"] in (0, 90, 180, 270), "page")
        for axis, length in (("x", "width"), ("y", "height")):
            require(type(a[axis]) in (float, int) and type(a[length]) in (float, int)
                    and a[axis] >= 0 and a[length] > 0 and a[axis] + a[length] <= 1.000000001, "region")
    elif kind == "text":
        keys(a, "block utf16 length prefix suffix")
        identifier(a["block"])
        require(type(a["utf16"]) is int and type(a["length"]) is int, "text-range")
        if utf16 is None:
            utf16 = content["text"].encode("utf-16-le")
        start, end = 2 * a["utf16"], 2 * (a["utf16"] + a["length"])
        require(0 <= start < end <= len(utf16) and utf16[start:end] == quote.encode("utf-16-le"), "quote")
        check_text_boundary(utf16, start)
        check_text_boundary(utf16, end)
        # Check only the context windows. Do not decode the whole document for every fragment.
        prefix, suffix = a["prefix"].encode("utf-16-le"), a["suffix"].encode("utf-16-le")
        require(utf16.endswith(prefix, 0, start) and utf16.startswith(suffix, end), "context")
    elif kind == "web":
        keys(a, "url capturedMS snapshot")
        require(nonempty(a["url"]) and type(a["capturedMS"]) is int, "web-anchor")
        url = urlsplit(a["url"])
        require(url.scheme in ("http", "https") and url.hostname and url.username is None
                and not any(ch.isspace() for ch in url.netloc)
                and url.password is None and ("snapshot" not in a or
                (isinstance(a["snapshot"], str) and a["snapshot"] == content.get("original"))), "web-snapshot")
    elif kind == "record":
        keys(a, "container key field")
        require(all(nonempty(a[key]) for key in ("container", "key", "field")), "record")
    elif kind == "node":
        keys(a, "id")
        identifier(a["id"])
    else:
        raise Invalid("unknown-anchor")
    return utf16


def check_history(r, prior):
    require(r.get("previous") == (prior[0] if prior else None), "history-chain")
    if prior:
        require(prior[1] == r["space"] and prior[2] == r["kind"] and prior[3] <= r["schema"]
                and prior[4] <= r["recordedMS"], "history-invariant")


class MemoryIndex:
    """Keep the original in-memory model for small archives and field-level comparison."""
    def __init__(self):
        self.records = {}
        self.heads = {}
        self.fragments = {}
        self.receipts = {}
        self.covered = set()
        self.folders = {}

    def add_folder(self, r):
        children = r["content"]["links"]
        for child in children:
            item = self.records[child["revision"]]
            require(item["kind"] not in NONMEMBERS and item["content"]["fields"].get("deleted") != "true",
                    "folder-target")
        self.folders[r["id"]] = [child["object"] for child in children]

    def check_folders(self):
        parents, visited = {}, {}
        for parent, children in self.folders.items():
            for child in children:
                require(child not in parents, "folder-multiple-parents")
                parents[child] = parent
        for start in self.folders:
            current = start
            while current in parents:
                prior = visited.get(current)
                require(prior != start, "folder-cycle")
                if prior is not None:
                    break
                visited[current] = start
                current = parents[current]

    def add_record(self, r, ids, location):
        obj, rev = r["id"], r["revision"]
        require(rev not in self.records, "duplicate-or-foreign-revision")
        check_history(r, self.heads.get(obj))
        self.heads[obj] = (rev, r["space"], r["kind"], r["schema"], r["recordedMS"])
        self.records[rev], self.fragments[rev] = r, ids

    def target(self, ref):
        rev = ref["revision"]
        require(rev in self.records and self.records[rev]["id"] == ref["object"], "wrong-target")
        if "fragment" in ref:
            require(ref["fragment"] in self.fragments[rev], "fragment-mismatch")

    def cover(self, ref):
        self.target(ref)
        require(ref["revision"] not in self.covered, "receipt-coverage")
        self.covered.add(ref["revision"])

    def add_receipt(self, receipt, location):
        require(receipt["id"] not in self.receipts, "receipt")
        self.receipts[receipt["id"]] = receipt

    def model(self, header):
        return dict(header, records=self.records, order=list(self.records), receipts=self.receipts)


class DiskIndex:
    """Disposable independent tables. No source text, title, quote, payload or original is copied."""
    def __init__(self, stack, directory, folder, compare):
        import sqlite3
        self.folder = folder
        self.order = stack.enter_context(tempfile.NamedTemporaryFile(dir=directory)) if compare else None
        self.db = stack.enter_context(closing(sqlite3.connect(directory / "checks.db")))
        # A failed pass is discarded in full. No other process opens this scratch file.
        self.db.executescript("""
            PRAGMA journal_mode=OFF;
            PRAGMA synchronous=OFF;
            PRAGMA mmap_size=0;
            PRAGMA cache_size=-24576;
            PRAGMA temp_store=MEMORY;
            CREATE TABLE versions(id BLOB PRIMARY KEY, obj BLOB, covered INTEGER, loc BLOB) WITHOUT ROWID;
            CREATE TABLE heads(obj BLOB PRIMARY KEY, rev BLOB, space TEXT, kind TEXT,
                               schema INTEGER, recorded INTEGER) WITHOUT ROWID;
            CREATE TABLE parts(rev BLOB, part BLOB, PRIMARY KEY(rev, part)) WITHOUT ROWID;
            CREATE TABLE requests(id BLOB PRIMARY KEY, loc BLOB) WITHOUT ROWID;
            CREATE TABLE deleted(rev BLOB PRIMARY KEY) WITHOUT ROWID;
            CREATE TABLE placements(parent BLOB, child BLOB, mark BLOB, PRIMARY KEY(parent,child)) WITHOUT ROWID;
            CREATE INDEX parentOf ON placements(child);
            BEGIN;
        """)

    def add_folder(self, r):
        # A single move can append the destination before detaching the previous parent.
        # Compare the final heads, never a transient intermediate snapshot.
        parent = binary(r["id"])
        self.db.execute("DELETE FROM placements WHERE parent=?", (parent,))
        for ref in r["content"]["links"]:
            child, rev = binary(ref["object"]), binary(ref["revision"])
            kind = self.db.execute("SELECT kind FROM heads WHERE obj=?", (child,)).fetchone()
            require(kind and kind[0] not in NONMEMBERS and
                    not self.db.execute("SELECT 1 FROM deleted WHERE rev=?", (rev,)).fetchone(),
                    "folder-target")
            self.db.execute("INSERT INTO placements VALUES(?,?,NULL)", (parent, child))

    def check_folders(self):
        require(not self.db.execute("SELECT 1 FROM placements GROUP BY child HAVING count(*) > 1 LIMIT 1").fetchone(),
                "folder-multiple-parents")
        # Mark ancestor paths on disk. No recursion and no in-memory set proportional to depth.
        cursor = b""
        while True:
            rows = self.db.execute("""
                SELECT DISTINCT parent FROM placements WHERE parent>? ORDER BY parent LIMIT 1024
                """, (cursor,)).fetchall()
            if not rows:
                return
            for (start,) in rows:
                current = start
                while True:
                    step = self.db.execute("SELECT parent,mark FROM placements WHERE child=?",
                                           (current,)).fetchone()
                    if not step:
                        break
                    require(step[1] != start, "folder-cycle")
                    if step[1] is not None:
                        break
                    self.db.execute("UPDATE placements SET mark=? WHERE child=?", (start, current))
                    current = step[0]
            cursor = rows[-1][0]

    def location(self, source):
        if self.order is None:
            return None
        number, start, raw = source
        return LOCATION.pack(number, start, len(raw), hashlib.sha256(raw).digest())

    def add_record(self, r, ids, location):
        obj, rev = binary(r["id"]), binary(r["revision"])
        result = self.db.execute("INSERT OR IGNORE INTO versions VALUES(?,?,0,?)",
                                 (rev, obj, self.location(location)))
        require(result.rowcount == 1, "duplicate-or-foreign-revision")
        metadata = (obj, rev, r["space"], r["kind"], r["schema"], r["recordedMS"])
        if "previous" in r:
            prior = self.db.execute("SELECT rev,space,kind,schema,recorded FROM heads WHERE obj=?",
                                    (obj,)).fetchone()
            require(prior is not None, "history-chain")
            check_history(r, (str(UUID(bytes=prior[0])).upper(), *prior[1:]))
            self.db.execute("INSERT OR REPLACE INTO heads VALUES(?,?,?,?,?,?)", metadata)
        else:
            inserted = self.db.execute("INSERT OR IGNORE INTO heads VALUES(?,?,?,?,?,?)", metadata)
            require(inserted.rowcount == 1, "history-chain")
        if r["content"]["fields"].get("deleted") == "true":
            self.db.execute("INSERT INTO deleted VALUES(?)", (rev,))
        if ids:
            self.db.executemany("INSERT INTO parts VALUES(?,?)", ((rev, binary(f)) for f in ids))
        if self.order is not None:
            self.order.write(rev)

    def target(self, ref):
        rev = binary(ref["revision"])
        row = self.db.execute("SELECT obj FROM versions WHERE id=?", (rev,)).fetchone()
        require(row and row[0] == binary(ref["object"]), "wrong-target")
        if "fragment" in ref:
            require(self.db.execute("SELECT 1 FROM parts WHERE rev=? AND part=?",
                                    (rev, binary(ref["fragment"]))).fetchone(), "fragment-mismatch")

    def cover(self, ref):
        result = self.db.execute("UPDATE versions SET covered=1 WHERE id=? AND obj=? AND covered=0",
                                 (binary(ref["revision"]), binary(ref["object"])))
        if result.rowcount != 1:
            self.target(ref)
            raise Invalid("receipt-coverage")

    def add_receipt(self, receipt, location):
        result = self.db.execute("INSERT OR IGNORE INTO requests VALUES(?,?)",
                                 (binary(receipt["id"]), self.location(location)))
        require(result.rowcount == 1, "receipt")

    def model(self, header):
        self.db.commit()
        self.db.execute("PRAGMA shrink_memory")
        self.header = header
        return self

    def rows(self, name):
        sql = ("SELECT id,loc FROM versions ORDER BY id" if name == "records"
               else "SELECT id,loc FROM requests ORDER BY id")
        return self.db.execute(sql)

    def reread(self, name, pointer):
        number, start, length, digest = LOCATION.unpack(pointer)
        key = self.chunks[name][number]
        f, size = regular_file(self.folder, key + ".jsonl", 32 * MIB + 1)
        with f:
            require(start + length < size, "file-integrity")
            f.seek(start)
            raw = f.read(length)
            require(len(raw) == length and hashlib.sha256(raw).digest() == digest, "file-integrity")
            return parse(raw)


def validate_reference(ref, library):
    keys(ref, "library object revision fragment")
    require(ref["library"] == library, "library-mismatch")
    identifier(ref["object"])
    identifier(ref["revision"])
    if "fragment" in ref:
        identifier(ref["fragment"])


def validate_content(r, originals, check_ref):
    c = r["content"]
    keys(c, "title text fragments links edge fields payload original occurredMS timeZone validFromMS "
            "validUntilMS knownMS precision uncertaintyMS")
    for field in ("occurredMS", "knownMS", "validFromMS", "validUntilMS", "uncertaintyMS"):
        if field in c:
            require(type(c[field]) is int, "invalid-time")
    for field in ("timeZone", "precision"):
        if field in c:
            require(valid_string(c[field]), "invalid-time")
    require(c.get("validFromMS", -(1 << 63)) <= c.get("validUntilMS", MAX_I64)
            and c.get("uncertaintyMS", 0) >= 0, "invalid-interval")
    require(valid_string(c["title"]) and c["title"].strip() and valid_string(c["text"])
            and isinstance(c["fields"], dict)
            and all(valid_string(k) and valid_string(v) for k, v in c["fields"].items()), "content")
    require(isinstance(c["fragments"], list) and len(c["fragments"]) <= 10_000
            and isinstance(c["links"], list) and len(c["links"]) <= 100_000, "content-limits")
    if "original" in c:
        require(c["original"] in originals, "inventory")
    ids = set()
    utf16 = None
    for fragment in c["fragments"]:
        utf16 = validate_anchor(fragment, c, utf16)
        require(fragment["id"] not in ids, "duplicate-fragment")
        ids.add(fragment["id"])
    payload = None
    if "payload" in c:
        require(isinstance(c["payload"], str), "payload")
        payload = base64.b64decode(c["payload"], validate=True)
        require(base64.b64encode(payload).decode("ascii") == c["payload"], "payload")
    for ref in c["links"]:
        check_ref(ref)
    if r["kind"] == "folder":
        title = c["title"]
        require(r["schema"] == 1 and title not in (".", "..") and "/" not in title and "\\" not in title
                and len(title.encode("utf-8")) <= 1024
                and all(unicodedata.category(ch) not in ("Cc", "Cf") for ch in title)
                and not c["text"] and not c["fragments"] and "payload" not in c and "original" not in c
                and (c["fields"].get("deleted") != "true" or not c["links"]), "folder-shape")
        children = {ref["object"] for ref in c["links"]}
        require(len(children) == len(c["links"]) and r["id"] not in children and
                all("fragment" not in ref for ref in c["links"]), "folder-target")
    if r["kind"] == "selection" and c["fields"].get("selection") == "1":
        require(payload is not None, "selection-payload")
        snapshot = parse(payload)
        require(isinstance(snapshot, dict) and snapshot["items"] == c["links"]
                and isinstance(snapshot["excluded"], list), "selection-order")
        seen = set()
        for ref in snapshot["excluded"]:
            check_ref(ref)
        for refs in (snapshot["items"], snapshot["excluded"]):
            for ref in refs:
                key = (ref["object"], ref["revision"], ref.get("fragment"))
                require(key not in seen, "selection-duplicate")
                seen.add(key)
    require((r["kind"] == "relation") == ("edge" in c), "relation-shape")
    if "edge" in c:
        edge = c["edge"]
        keys(edge, "from to kind status")
        require(nonempty(edge["kind"]) and nonempty(edge["status"]), "edge-kind")
        check_ref(edge["from"])
        check_ref(edge["to"])
    return ids


def inspect(folder, index=None):
    m = parse(checked_file(folder, "manifest.json", 64 * MIB))
    keys(m, "format version library partial versions records receipts originals")
    require(m["format"] == "org.lifeos.archive" and type(m["version"]) is int
            and m["version"] == 1, "unsupported-version")
    require(type(m["partial"]) is bool, "invalid-partial-marker")
    require(type(m["versions"]) is int and m["versions"] >= 0
            and isinstance(m["originals"], dict), "inventory")
    library = identifier(m["library"])
    for key, count in m["originals"].items():
        require(SHA.fullmatch(key) and type(count) is int and 0 <= count <= 256 * MIB, "invalid-original")
        size = checked_file(folder, key + ".bin", count, key, retain=False)
        require(size == count, "size-mismatch")
    if index is None:
        index = MemoryIndex()
    if isinstance(index, DiskIndex):
        index.chunks = {"records": m["records"], "receipts": m["receipts"]}

    def check_ref(ref):
        validate_reference(ref, library)
        index.target(ref)

    files = set()
    objects = versions = fragment_count = total_links = 0
    for r, location in lines(folder, m["records"]):
        keys(r, "library id kind space schema content revision previous author reason recordedMS")
        require(type(r["recordedMS"]) is int and KIND.fullmatch(r["kind"]), "recorded-time-or-kind")
        identifier(r["id"])
        identifier(r["revision"])
        require(r["library"] == library, "duplicate-or-foreign-revision")
        require(nonempty(r["author"]) and nonempty(r["reason"]) and type(r["schema"]) is int
                and r["schema"] > 0 and r["space"] in SPACES, "metadata")
        if "previous" in r:
            identifier(r["previous"])
        ids = validate_content(r, m["originals"], check_ref)
        if r["kind"] == "folder":
            index.add_folder(r)
        index.add_record(r, ids, location)
        if "original" in r["content"]:
            files.add(r["content"]["original"])
        versions += 1
        objects += "previous" not in r
        fragment_count += len(ids)
        total_links += len(r["content"]["links"]) + 2 * ("edge" in r["content"])
    require(len(files) == len(m["originals"]) and versions == m["versions"], "inventory")
    index.check_folders()
    receipts = covered = 0
    for receipt, location in lines(folder, m["receipts"]):
        keys(receipt, "id fingerprint versions")
        identifier(receipt["id"])
        require(SHA.fullmatch(receipt["fingerprint"]) and isinstance(receipt["versions"], list)
                and receipt["versions"], "receipt")
        index.add_receipt(receipt, location)
        receipts += 1
        for ref in receipt["versions"]:
            validate_reference(ref, library)
            require("fragment" not in ref, "receipt-coverage")
            index.cover(ref)
            covered += 1
    require(m["partial"] or covered == versions, "receipt-incomplete")
    inventory = {"objects": objects, "versions": versions, "receipts": receipts, "links": total_links,
                 "fragments": fragment_count, "originals": len(files), "bytes": sum(m["originals"].values())}
    header = {k: m[k] for k in ("library", "version", "partial", "originals")}
    return inventory, index.model(header)


def differences(left, right, path=""):
    if type(left) != type(right):
        yield path
    elif isinstance(left, dict):
        for k in sorted(set(left) | set(right)):
            # Diagnostics never include body text or arbitrary field names.
            safe = k if "/fields" not in path else hashlib.sha256(k.encode()).hexdigest()[:16]
            where = path + "/" + safe
            if k not in left or k not in right:
                yield where
            else:
                yield from differences(left[k], right[k], where)
    elif isinstance(left, list):
        if len(left) != len(right):
            yield path + "/length"
        for i, (a, b) in enumerate(zip(left, right)):
            yield from differences(a, b, path + "/" + str(i))
    elif left != right:
        yield path


def row_differences(left, right, name):
    """Merge indexes in UUID order and reread only changed rows for field-level reasons."""
    left_rows, right_rows = left.rows(name), right.rows(name)
    a, b = next(left_rows, None), next(right_rows, None)
    while a is not None or b is not None:
        if b is None or (a is not None and a[0] < b[0]):
            yield "/" + name + "/" + str(UUID(bytes=a[0])).upper()
            a = next(left_rows, None)
        elif a is None or b[0] < a[0]:
            yield "/" + name + "/" + str(UUID(bytes=b[0])).upper()
            b = next(right_rows, None)
        else:
            if a[1][-32:] != b[1][-32:]:
                path = "/" + name + "/" + str(UUID(bytes=a[0])).upper()
                yield from differences(left.reread(name, a[1]), right.reread(name, b[1]), path)
            a, b = next(left_rows, None), next(right_rows, None)


def bounded_differences(left, right, n, m):
    for key in ("library", "order", "originals", "partial", "receipts", "records", "version"):
        if key == "order":
            if n != m:
                yield "/order/length"
            left.order.seek(0)
            right.order.seek(0)
            for i in range(min(n, m)):
                a, b = left.order.read(16), right.order.read(16)
                require(len(a) == len(b) == 16, "index-io")
                if a != b:
                    yield "/order/" + str(i)
        elif key in ("records", "receipts"):
            yield from row_differences(left, right, key)
        elif key == "originals":
            # Each side is bounded by the manifest size. Avoid an additional union of all keys.
            a, b = left.header[key], right.header[key]
            changed = sorted(k for k in a if a[k] != b.get(k))
            added = sorted(k for k in b if k not in a)
            for digest in heapq.merge(changed, added):
                yield "/originals/" + digest
        else:
            yield from differences(left.header[key], right.header[key], "/" + key)


def verify(archive, compare=None, bounded=False):
    with ExitStack() as stack:
        def load(folder):
            if not bounded:
                return inspect(folder)
            directory = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="lifeos-verify-")))
            return inspect(folder, DiskIndex(stack, directory, folder, compare is not None))

        inventory, model = load(archive)
        result = {"valid": True, "inventory": inventory}
        if compare is not None:
            other, second = load(compare)
            delta = (bounded_differences(model, second, inventory["versions"], other["versions"])
                     if bounded else differences(model, second))
            count, first = 0, []
            for path in delta:
                count += 1
                if count <= 1000:
                    first.append(path)
            result.update(equivalent=(count == 0), differenceCount=count, differences=first)
        return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--compare", type=Path, help="check and structurally compare a second archive")
    parser.add_argument("--bounded", action="store_true",
                        help="keep only per-row metadata in a disposable private SQLite index")
    args = parser.parse_args()
    try:
        if args.bounded:
            import sqlite3
            failures = (sqlite3.Error,)
        else:
            failures = ()
        try:
            result = verify(args.archive, args.compare, args.bounded)
        except failures as error:
            raise Invalid("index-io") from error
        print(json.dumps(result, indent=2))
        return 0 if result.get("equivalent", True) else 2
    except (ValueError, KeyError, IndexError, AttributeError, TypeError, RecursionError,
            OverflowError, OSError, ImportError, MemoryError) as error:
        print(json.dumps({"valid": False,
                          "error": str(error) if isinstance(error, Invalid) else type(error).__name__}))
        return 1


if __name__ == "__main__":
    sys.exit(main())

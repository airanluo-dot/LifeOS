#!/usr/bin/env python3
"""Read-only checker for org.lifeos.control v1. No LifeOS, database or network."""
from __future__ import annotations

import argparse
import csv
from dataclasses import dataclass, field
from decimal import Decimal, InvalidOperation
import io
import json
import math
import os
from pathlib import Path
import re
import stat
import struct
import sys
import unicodedata
import zlib

MAX_FILE = 24 * 1024 * 1024
MAX_JSON = 8 * 1024 * 1024
MAX_ITEMS = 8_192
MAX_DEPTH = 48
MAX_NODES = 160_000
GROUPS = ("agents", "workflows", "tools", "runs", "artifacts")
SENSITIVE = {
    "apikey", "apisecret", "accesstoken", "refreshtoken", "bearertoken", "credential",
    "credentials", "secret", "password", "passphrase", "authorization", "authorizationheader",
    "keychain", "keychainitem", "privatekey", "apitoken", "token", "clientsecret", "secretkey",
    "sessioncookie", "accesskey",
}
IDENTIFIER = re.compile(r"[A-Za-z_][A-Za-z0-9_.-]*")
UUID = re.compile(r"[a-fA-F0-9]{8}-(?:[a-fA-F0-9]{4}-){3}[a-fA-F0-9]{12}")
AMBIGUOUS = {"y", "n", "yes", "no", "on", "off", "true", "false", "null", "~"}


class Invalid(Exception):
    """Only constant diagnostic codes may cross the reporting boundary."""


def check(valid, code="malformed"):
    if not valid:
        raise Invalid(code)


@dataclass(frozen=True)
class Number:
    # Compare exact decimals, including integers beyond JavaScript's exact range.
    # No equality between booleans, numbers and numeric-looking strings.
    value: Decimal
    literal: str = field(compare=False)

    @classmethod
    def parse(cls, token):
        check(len(token) <= 128)
        number = float(token)
        check(math.isfinite(number))
        if number == 0:
            # A literal zero is fine. Reject a nonzero number that underflows
            # to zero, just as Foundation does before the codec preserves it.
            check(not any(c in "123456789" for c in token.lower().split("e")[0]))
        if "e" in token.lower():
            mantissa, power = token.lower().split("e")
            token = (mantissa if "." in mantissa else mantissa + ".0") + "e" + (
                power if power.startswith(("+", "-")) else "+" + power)
            check(len(token) <= 128, "quota")
        return cls(Decimal(0) if number == 0 else Decimal(token), token)


def unique(pairs):
    result, seen = {}, set()
    for key, value in pairs:
        check(len(key.encode()) <= 512, "quota")
        normalized = unicodedata.normalize("NFC", key)
        check(normalized not in seen, "duplicate")
        seen.add(normalized)
        result[key] = value
    return result


@dataclass
class DecodeBudget:
    # A JSON value can have at most one key. Bound tokens shared across all
    # cells and fences in a file, before the exact post-decoding value count.
    remaining: int = MAX_NODES * 2


def parse_json(text, budget=None):
    if budget is None:
        budget = DecodeBudget()
    depth = 0
    quoted = escaped = literal = False
    for char in text:
        if escaped:
            escaped = False
        elif quoted and char == "\\":
            escaped = True
        elif char == '"':
            if not quoted:
                budget.remaining -= 1
            quoted = not quoted
        elif not quoted:
            if char in "[{":
                budget.remaining -= 1
                depth += 1
                check(depth <= MAX_DEPTH + 1, "quota")
            elif char in "]}":
                depth -= 1
                check(depth >= 0)
            token = char not in "[]{}:, \r\n\t"
            if token and not literal:
                budget.remaining -= 1
            literal = token
            check(budget.remaining >= 0, "quota")
    check(budget.remaining >= 0, "quota")
    return json.loads(text, object_pairs_hook=unique, parse_float=Number.parse,
                      parse_int=Number.parse, parse_constant=Number.parse)


def unpack(data):
    # Exact, non-overlapping local and central headers. Never follow a member name.
    name = b"control.json"
    start, end = 30 + len(name), len(data) - 22
    offset = end - 46 - len(name)
    check(offset >= start, "zip")
    check(struct.unpack_from("<4s4H2IH", data, end) ==
          (b"PK\x05\x06", 0, 0, 1, 1, end - offset, offset, 0), "zip")
    check(data[:4] == b"PK\x03\x04" and data[offset:offset + 4] == b"PK\x01\x02", "zip")
    check(data[offset + 6:offset + 32] == data[4:30], "zip")
    check(data[30:start] == data[offset + 46:end] == name, "zip")
    comment_size, disk, _, attrs, position = struct.unpack_from("<3HII", data, offset + 32)
    version, flags, method, _, _, crc, compressed, size, length, extra = struct.unpack_from(
        "<5H3I2H", data, 4)
    check(0 == comment_size == disk == position == extra and version <= 20
          and flags in (0, 0x800) and method in (0, 8) and length == len(name)
          and compressed == offset - start and not attrs & 0x10
          and stat.S_IFMT(attrs >> 16) in (0, stat.S_IFREG), "zip")
    check(size <= MAX_JSON, "quota")
    payload = data[start:offset]
    if method == 8:
        stream = zlib.decompressobj(-15)
        payload = stream.decompress(payload, size + 1)
        check(stream.eof and not stream.unused_data and not stream.unconsumed_tail, "zip")
    check(len(payload) == size and zlib.crc32(payload) == crc, "zip")
    return payload


def lines(text):
    check(text.count("\n") <= 2 * MAX_NODES + 256, "quota")
    text = text.replace("\r\n", "\n")
    check("\r" not in text)
    return text.split("\n")


def markdown(text):
    budget = DecodeBudget()
    source = iter(line for line in lines(text) if line)
    check(next(source, None) == "# LifeOS Agent Control Center")
    result = {}
    fence = chr(96) * 3
    for key in ("manifest", *GROUPS):
        check(next(source, None) == f"## {key}" and next(source, None) == fence + "json")
        content = []
        for line in source:
            if line == fence:
                break
            content.append(line)
        else:
            raise Invalid("malformed")
        entry = parse_json("\n".join(content), budget)
        if key == "manifest":
            check(isinstance(entry, dict) and set(entry).isdisjoint(GROUPS))
            result = entry
        else:
            result[key] = entry
    check(next(source, None) is None)
    return result


def check_csv(text):
    # csv.reader(strict=True) still accepts naked quotes in an unquoted
    # column and bare CRs. Also bound columns before allocating a row.
    columns = 1
    start = True
    quoted = closed = cr = False
    for char in text:
        if quoted:
            if char == '"':
                quoted, closed = False, True
            continue
        if cr:
            check(char == "\n")
            cr = False
        if char == '"':
            check(start or closed)
            quoted, closed, start = True, False, False
        elif char == "\r":
            cr = True
        elif char in ",\n":
            if char == ",":
                columns += 1
                check(columns <= 4)
            else:
                check(columns == 4)
                columns = 1
            start, closed = True, False
        else:
            check(not closed)
            start = False
    check(not quoted and not cr)


def table(text):
    budget = DecodeBudget()
    check_csv(text)
    csv.field_size_limit(MAX_FILE)
    reader = csv.reader(io.StringIO(text, newline=""), strict=True)
    check(next(reader, None) == ["section", "index", "field", "value"])
    groups = {key: {} for key in ("manifest", *GROUPS)}
    for n, row in enumerate(reader):
        check(n < MAX_NODES, "quota")
        check(len(row) == 4)
        key, position, name, cell = row
        check(key in groups and re.fullmatch(r"0|[1-9][0-9]{0,4}", position))
        index = int(position)
        check(index < MAX_ITEMS and (key != "manifest" or index == 0))
        if not IDENTIFIER.fullmatch(name):
            name = parse_json(name, budget)
        check(isinstance(name, str) and (key != "manifest" or name not in GROUPS))
        if cell.startswith("'-"):
            cell = cell[1:]
        record = groups[key].setdefault(index, {})
        check(name not in record, "duplicate")
        record[name] = parse_json(cell, budget)
    check(0 in groups["manifest"])
    data = groups["manifest"][0]
    for key in GROUPS:
        check(sorted(groups[key]) == list(range(len(groups[key]))))
        data[key] = [unique(groups[key][i].items()) for i in range(len(groups[key]))]
    return unique(data.items())


def yaml_pair(body):
    if not body or body[0] in "[{":
        return None
    if body[0] == '"':
        key, end = json.JSONDecoder().raw_decode(body)
    elif body[0] == "'":
        end = 1
        while True:
            end = body.find("'", end) + 1
            check(end)
            if not body.startswith("'", end):
                break
            end += 1
        key = body[1:end - 1].replace("''", "'")
    else:
        end = body.find(":")
        if end < 0:
            return None
        key = body[:end]
        if not IDENTIFIER.fullmatch(key) or key.lower() in AMBIGUOUS:
            return None
    if not body.startswith(":", end) or (end + 1 < len(body) and body[end + 1] != " "):
        return None
    return key, body[end + 1:].lstrip(" ")


def yaml_value(text, budget):
    if text.startswith("'"):
        check(len(text) >= 2 and text.endswith("'") and "'" not in text[1:-1].replace("''", ""))
        return text[1:-1].replace("''", "'")
    if (text[0] in '"[{' or text in ("true", "false", "null") or
            (text[0] in "0123456789-" and not UUID.fullmatch(text))):
        return parse_json(text, budget)
    check(text.lower() not in AMBIGUOUS and "#" not in text and ": " not in text
          and not text.endswith((":", " "))
          and (text[0].isalpha() or ord(text[0]) >= 128 or text[0] == "_" or UUID.fullmatch(text)))
    return text


def yaml(text):
    # Closed YAML 1.2 profile. No loader, tag resolver or alias expansion.
    check(not re.search(r"[\x00-\x09\x0b-\x0c\x0e-\x1f\x7f-\x9f\u2028\u2029\ufeff\ufffe\uffff]", text))
    budget = DecodeBudget()
    pending = []
    for line in lines(text):
        body = line.lstrip(" ")
        if not body or body.startswith("#"):
            continue
        level = len(line) - len(body)
        check(level <= 2 * MAX_DEPTH, "quota")
        if body.startswith("- ") and yaml_pair(body[2:]) is not None:
            pending.extend([(level, "-"), (level + 2, body[2:])])
        else:
            pending.append((level, body))
    if pending and pending[0][1] == "---":
        pending = pending[1:]
    if pending and pending[-1][1] == "...":
        pending.pop()
    check(pending and pending[0][0] == 0)
    if pending[0][1].startswith("{"):
        return parse_json("\n".join(line for _, line in pending))
    pending.reverse()

    def seq(item):
        return item[1] == "-" or item[1].startswith("- ")

    def block(depth):
        check(depth <= MAX_DEPTH, "quota")
        level, array = pending[-1][0], seq(pending[-1])
        values = []
        while pending and pending[-1][0] == level and seq(pending[-1]) == array:
            _, body = pending.pop()
            if array:
                raw = body[2:]
            else:
                pair = yaml_pair(body)
                check(pair is not None)
                key, raw = pair
            if raw:
                value = yaml_value(raw, budget)
            else:
                check(pending and (pending[-1][0] > level or
                      (not array and pending[-1][0] == level and seq(pending[-1]))))
                value = block(depth + 1)
            values.append(value if array else (key, value))
        return values if array else unique(values)

    result = block(0)
    check(not pending)
    return result


def verify(root):
    check(type(root) is dict and root.get("format") == "org.lifeos.control", "format")

    def version(value):
        check(isinstance(value, dict) and isinstance(value.get("version"), Number)
              and value["version"].literal == "1", "version")

    version(root)
    items = 0
    for key in GROUPS:
        check(isinstance(root.get(key), list), "collection")
        items += len(root[key])
        check(items <= MAX_ITEMS, "quota")
        for entry in root[key]:
            version(entry)
            if key == "runs" and "toolBindings" in entry:
                check(isinstance(entry["toolBindings"], list))
                for wrapper in entry["toolBindings"]:
                    version(wrapper)
            if key == "artifacts" and isinstance(entry.get("record"), dict) and "schema" in entry["record"]:
                version({"version": entry["record"]["schema"]})
    remaining = MAX_NODES

    def size(value, depth=0):
        nonlocal remaining
        remaining -= 1
        check(depth <= MAX_DEPTH and remaining >= 0, "quota")
        if isinstance(value, dict):
            count = 2 + max(len(value) - 1, 0)
            for name, child in value.items():
                check(len(name.encode()) <= 512, "quota")
                normalized = unicodedata.normalize("NFKD", name).lower()
                check("".join(c for c in normalized if c.isalnum()) not in SENSITIVE, "sensitive")
                count += literal_size(name) + 1 + size(child, depth + 1)
            return count
        if isinstance(value, list):
            return 2 + max(len(value) - 1, 0) + sum(size(child, depth + 1) for child in value)
        if isinstance(value, Number):
            return len(value.literal)
        return literal_size(value)

    def literal_size(value):
        if not isinstance(value, str):
            return len(json.dumps(value))
        check("\x00" not in value)
        extra = sum(4 if c in "\b\f" else 6 - len(c.encode()) for c in
                    re.findall(r"[\b\f\x7f-\x9f\u2028\u2029\ufeff\ufffe\uffff]", value))
        return len(json.dumps(value, ensure_ascii=False).encode()) + extra

    check(size(root) <= MAX_JSON, "quota")
    return root


def read(path: Path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as file:
        info = os.fstat(file.fileno())
        check(stat.S_ISREG(info.st_mode), "file")
        check(info.st_size <= MAX_FILE, "quota")
        data = file.read(MAX_FILE + 1)
        check(len(data) == info.st_size, "file")
    ext = path.suffix.lower()
    if ext == ".zip":
        data = unpack(data)
    parsers = {
        ".md": markdown, ".markdown": markdown, ".csv": table, ".yaml": yaml,
        ".yml": yaml, ".json": parse_json, ".zip": parse_json,
    }
    check(ext in parsers, "format")
    check(b"\0" not in data)
    return verify(parsers[ext](data.decode("utf-8-sig")))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path)
    parser.add_argument("--compare", type=Path)
    args = parser.parse_args()
    try:
        doc = read(args.input)
        report = {"valid": True, "counts": {group: len(doc[group]) for group in GROUPS}}
        if args.compare:
            other = read(args.compare)
            report["equivalent"] = doc == other
            changed = [key for key in GROUPS if doc[key] != other[key]]
            meta = lambda record: {key: value for key, value in record.items() if key not in GROUPS}
            if meta(doc) != meta(other):
                changed.append("manifest")
            report["changed"] = changed
        print(json.dumps(report, sort_keys=True))
        return 0 if report.get("equivalent", True) else 2
    except (OSError, Invalid, UnicodeError, csv.Error, ValueError, zlib.error, InvalidOperation,
            OverflowError, RecursionError, struct.error) as error:
        print(json.dumps({"valid": False, "error": str(error) if isinstance(error, Invalid) else "malformed"}))
        return 1


if __name__ == "__main__":
    sys.exit(main())

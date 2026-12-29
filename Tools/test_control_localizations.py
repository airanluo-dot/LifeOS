#!/usr/bin/env python3
"""Guard Cocoa format arguments and both languages, including new control views."""
import json
from pathlib import Path
import re

APP = Path(__file__).resolve().parents[1] / "App"
QUOTED = r'"(?:[^"\\]|\\.)*"'
ENTRY = re.compile(r"^(" + QUOTED + r")\s*=\s*(" + QUOTED + r");$")
FORMAT = re.compile(r"%(?:[0-9]+\$)?(?:[-+0 #]*[0-9]*(?:\.[0-9]+)?(?:hh?|ll?|z|t|j|q)?[diuoxXfFeEgGaAcCsSp@]|%)")


def read(locale):
    items = {}
    path = APP / f"{locale}.lproj" / "Localizable.strings"
    for i, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = line.strip()
        if not line or line.startswith(("//", "/*")):
            continue
        record = ENTRY.fullmatch(line)
        if not record:
            raise ValueError(f"{path}:{i} malformed strings entry")
        key, value = map(json.loads, record.groups())
        if key in items or not value.strip():
            raise ValueError(f"{path}:{i} duplicate or empty translation {key}")
        items[key] = value
    return items


def main():
    english = read("en")
    chinese = read("zh-Hans")
    missing = english.keys() ^ chinese.keys()
    if missing:
        raise ValueError(f"Translation mismatch: {sorted(missing)}")
    for key in english:
        if FORMAT.findall(english[key]) != FORMAT.findall(chinese[key]):
            raise ValueError(f"Invalid argument order in {key}")
    # The synchronized Xcode group compiles Model and Views in the same module.
    basenames = set()
    for source in APP.rglob("*.swift"):
        if source.name.casefold() in basenames:
            raise ValueError(f"Duplicate Swift filename in macOS target: {source.name}")
        basenames.add(source.name.casefold())
        for raw in re.findall(r"\b(?:tr|fmt)\(\s*(" + QUOTED + ")", source.read_text(encoding="utf-8")):
            if "\\(" in raw or json.loads(raw) not in english:
                raise ValueError(f"{source}: missing or interpolated key {raw}")
    print(f"Swift localization: {len(english)} English and Simplified Chinese entries, format arguments checked")


if __name__ == "__main__":
    main()

#!/usr/bin/env bash
# Portable contract suite. All inputs are generated or checked-in synthetic fixtures.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swift --version
swift test
swift test -c release
swift build --product lifeos -c release
bin="$(swift build -c release --show-bin-path)/lifeos"
"$bin" crash-test
python3 Tools/test_mcp.py "$bin"
python3 -B Tools/test_verify.py
"$bin" sample "$tmp/scenario"
"$bin" check "$tmp/scenario/Library.sqlite"
python3 Tools/verify.py "$tmp/scenario/Study.lifeos" --compare "$tmp/scenario/RoundTrip.lifeos"
"$bin" restore Examples/Study.lifeos "$tmp/historical.sqlite"
"$bin" export "$tmp/historical.sqlite" "$tmp/roundtrip"
python3 Tools/verify.py Examples/Study.lifeos --compare "$tmp/roundtrip"
LIFEOS_EXTENSION_SAMPLE="$PWD/Examples/Extensions/RepairLog" swift test -c release --skip-build --filter extensionHandoff

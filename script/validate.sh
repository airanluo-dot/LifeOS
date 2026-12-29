#!/usr/bin/env bash
# Portable contract suite. All inputs are generated or checked-in synthetic fixtures.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
swift --version
jobs="${LIFEOS_BUILD_JOBS:-4}"
swift test -j "$jobs"
swift test -j "$jobs" -c release
swift build -j "$jobs" --product lifeos -c release
bin="$(swift build -c release --show-bin-path)/lifeos"
"$bin" crash-test
python3 Tools/test_mcp.py "$bin"
python3 -B Tools/test_verify.py
python3 -B Tools/test_control_localizations.py
python3 -B Tools/test_verify_exchange.py
python3 -B Tools/verify_exchange.py Examples/Control/Study.json
python3 -B Tools/test_control.py "$bin"
python3 -B Tools/test_control_resources.py "$bin"
"$bin" sample "$tmp/scenario"
"$bin" check "$tmp/scenario/Library.sqlite"
python3 Tools/verify.py "$tmp/scenario/Study.lifeos" --compare "$tmp/scenario/RoundTrip.lifeos"
"$bin" restore Examples/Study.lifeos "$tmp/historical.sqlite"
"$bin" export "$tmp/historical.sqlite" "$tmp/roundtrip"
python3 Tools/verify.py Examples/Study.lifeos --compare "$tmp/roundtrip"
LIFEOS_EXTENSION_SAMPLE="$PWD/Examples/Extensions/RepairLog" swift test -c release --skip-build --filter extensionHandoff

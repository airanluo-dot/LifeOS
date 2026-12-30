#!/bin/bash
# Compile only the production Keychain adapter and its inert data types.
set -euo pipefail
if [[ $# -ne 0 || "${LIFEOS_TEST_EPHEMERAL_KEYCHAIN:-}" != 1 ]]; then
    echo 'Requires LIFEOS_TEST_EPHEMERAL_KEYCHAIN=1 and accepts no arguments.' >&2
    exit 2
fi
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 || "$(sw_vers -productVersion)" != 27.* ]]; then
    echo 'Requires Apple Silicon, macOS 27 and an unlocked login Keychain.' >&2
    exit 2
fi
cd "$(dirname "$0")/.."
umask 077
work="$(mktemp -d "${TMPDIR:-/tmp}/LifeOS-Credential.XXXXXXXX")"
trap 'rm -f "$work/check"; rmdir "$work"' EXIT
xcrun --sdk macosx swiftc -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 \
    -D LIFEOS_NETWORK_SERVICE \
    Sources/LifeAgent/Providers/Transport/TransportContract.swift \
    Sources/LifeAgent/Providers/Transport/ModelCredentials.swift \
    Tests/NativeCredential/ProviderCredentialTests.swift \
    -o "$work/check"
"$work/check"

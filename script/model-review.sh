#!/bin/bash
# Only the synthetic sample library is eligible for this test. No implicit download.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$#" == 1 && "$1" == "--apple" ]]; then
    if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 || "$(sw_vers -productVersion)" != 27.* ]]; then
        echo "Requires Apple Silicon, macOS 27 and an available Apple Intelligence model." >&2
        exit 2
    fi
    export LIFEOS_TEST_APPLE=1
    exec swift test --filter LocalModelIntegration.apple
fi

if [[ "$#" != 2 || "$1" != /* || "$2" != /* || ! -x "$1" || ! -f "$2" ]]; then
    echo "Usage: $0 --apple | /absolute/path/llama-completion /absolute/path/Qwen3-4B-Q4_K_M.gguf" >&2
    exit 2
fi

expected=7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5
if command -v sha256sum >/dev/null; then
    actual=$(sha256sum < "$2" | awk '{print $1}')
else
    actual=$(shasum -a 256 < "$2" | awk '{print $1}')
fi
if [[ "$expected" != "$actual" ]]; then
    echo 'Unexpected model digest. See Docs/Agent.md for the pinned fixture model.' >&2
    exit 2
fi
export LIFEOS_TEST_QWEN=1 LIFEOS_LLAMA_COMPLETION="$1" LIFEOS_GGUF="$2"
exec swift test --filter LocalModelIntegration.qwen

#!/usr/bin/env bash
# Explicit opt-in. Use only on a clean CI machine or an isolated synthetic macOS account.
# A second opt-in, LIFEOS_TEST_MAC_SAVE=1, is checked by the driver together
# with GitHub-hosted runner metadata. Other runs end at the export preview.
set -euo pipefail
if [[ "${LIFEOS_TEST_MAC_MODEL:-}" != 1 || "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ||
      "$(sw_vers -productVersion)" != 27.* || $# != 1 || "$1" != --download ]]; then
  echo "Requires LIFEOS_TEST_MAC_MODEL=1, --download and Apple Silicon macOS 27." >&2
  exit 2
fi
model_test_error() {
  printf '%s\n' "$1" >&2
  exit 1
}
cd "$(dirname "$0")/.." 2>/dev/null || model_test_error "Cannot open the project."
umask 077
root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
work="$(mktemp -d "$root/LifeOS-Model.XXXXXXXX" 2>/dev/null)" || model_test_error "Cannot create private model workspace."
trap 'rm -rf "$work" 2>/dev/null || model_test_error "Model workspace cleanup failed."' EXIT
dd="${LIFEOS_DERIVED_DATA:-$work/DerivedData}"
result="${LIFEOS_MODEL_RESULT:-$work/LocalModel.xcresult}"
[[ ! -e "$result" && ! -L "$result" ]] || model_test_error "Choose a new test result bundle."
fetch() {
  local url="$1" file="$2" sha="$3"
  # Keep local curl configuration and any credentials in it out of fixture downloads.
  curl --disable --fail --location --silent --retry 2 --max-time 480 \
    --proto '=https' --proto-redir '=https' --output "$work/$file" "$url" 2>/dev/null \
    || model_test_error "Cannot download the approved $file fixture."
  (cd "$work" && printf '%s  %s\n' "$sha" "$file" | shasum -a 256 -c -) 2>/dev/null \
    || model_test_error "Unexpected digest for $file."
}
model="Qwen3-4B-Q4_K_M.gguf"
fetch 'https://github.com/ggml-org/llama.cpp/releases/download/b7348/llama-b7348-bin-macos-arm64.tar.gz' \
  server.tar.gz 3b70d5e655a9373ac8c24fc1c03189a208c5310b35facbae48c6a20a4ebe4126
fetch "https://huggingface.co/Qwen/Qwen3-4B-GGUF/resolve/bc640142c66e1fdd12af0bd68f40445458f3869b/$model" \
  "$model" 7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5
tar -xzf "$work/server.tar.gz" -C "$work" 2>/dev/null || model_test_error "Cannot unpack the approved server."
[[ "$(lipo -archs "$work/llama-b7348/llama-server" 2>/dev/null)" == arm64 ]] \
  || model_test_error "Expected an Apple Silicon server."
python3 -B Tools/test_mac_model.py "$work" "$dd" "$result"

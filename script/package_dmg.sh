#!/usr/bin/env bash
# Build a signed LifeOS.app into a read-only, drag-to-Applications disk image.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ $(uname -s) != Darwin || $(uname -m) != arm64 ]]; then
  echo 'Requires Apple Silicon macOS and Xcode 27.' >&2
  exit 69
fi
if [[ $# -gt 1 ]]; then echo "usage: $0 [path/to/LifeOS.app]" >&2; exit 2; fi
if [[ $# -eq 0 ]]; then CONFIGURATION=Release ./script/build_and_run.sh --build; fi
app="${1:-$PWD/DerivedData/Build/Products/Release/LifeOS.app}"
[[ -d "$app" && "$(basename "$app")" == LifeOS.app ]]
codesign --verify --strict --deep "$app"
info="$app/Contents/Info.plist"
[[ $(plutil -extract CFBundleIdentifier raw "$info") == dev.airanluo.LifeOS ]]
[[ $(lipo -archs "$app/Contents/MacOS/LifeOS") == arm64 ]]
version="$(plutil -extract CFBundleShortVersionString raw "$info")"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
name="LifeOS-$version-arm64.dmg"
mkdir -p dist
work="$(mktemp -d "$PWD/dist/.package.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
python3 -m venv "$work/venv"
python="$work/venv/bin/python"
"$python" -m pip install --disable-pip-version-check --only-binary=:all: --require-hashes \
  -r script/installer/requirements.txt
xcrun swift script/installer/Background.swift "$work"
tiffutil -cathidpicheck "$work/Install.png" "$work/Install@2x.png" -out "$work/Install.tiff"
"$python" script/installer/image.py "$app" "$work/$name" "$work"
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
  # Launch only the verified copy in the disposable runner, after ejecting the DMG.
  copy="$work/Applications/LifeOS.app"
  /usr/bin/open -n "$copy" --args -AppleLanguages '(zh-Hans)' -AppleLocale zh_CN
  sleep 5
  pid="$(xcrun swift script/application.swift verify "$copy")"
  ps -p "$pid" -o command= | grep -F "$copy/Contents/MacOS/LifeOS"
  xcrun swift script/window.swift "$pid" "$RUNNER_TEMP/Windows/Installed.png"
  xcrun swift script/application.swift quit "$copy"
fi
mv -f "$work/$name" "dist/$name"
(cd dist && shasum -a 256 "$name" | tee "$name.sha256")
echo "Verified $PWD/dist/$name"

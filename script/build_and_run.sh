#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-run}"
configuration="${CONFIGURATION:-Debug}"
case "$mode" in
  run|--debug|--logs|--telemetry|--verify|--build) ;;
  *) echo "usage: $0 [--verify|--debug|--logs|--telemetry|--build]" >&2; exit 2 ;;
esac
case "$configuration" in Debug|Release) ;; *) echo "Invalid CONFIGURATION" >&2; exit 2 ;; esac
if [[ $(uname -s) != Darwin || $(uname -m) != arm64 ]] || ! command -v xcodebuild >/dev/null; then
  echo "LifeOS requires Apple Silicon with Xcode 27 and macOS 27 SDK. Run swift test for portable checks." >&2
  exit 69
fi
sdk="$(xcrun --sdk macosx --show-sdk-version)"
if [[ ${sdk%%.*} -lt 27 ]]; then echo "macOS 27 SDK required, found $sdk" >&2; exit 69; fi
dd="${LIFEOS_DERIVED_DATA:-$PWD/DerivedData}"
bundle="$dd/Build/Products/$configuration/LifeOS.app"
binary="$bundle/Contents/MacOS/LifeOS"
if [[ "$mode" != --build ]]; then
  version="$(sw_vers -productVersion)"
  if [[ ${version%%.*} -lt 27 ]]; then echo "macOS 27 required to launch" >&2; exit 69; fi
  # Ask only this development build to quit. Do not force-kill a different library session.
  if pgrep -fx "$binary" >/dev/null; then
    osascript -e "tell application \"$bundle\" to quit"
    for attempt in {1..30}; do pgrep -fx "$binary" >/dev/null || break; sleep 0.2; done
    if pgrep -fx "$binary" >/dev/null; then echo "LifeOS is still running" >&2; exit 1; fi
  fi
fi
xcodebuild -project LifeOS.xcodeproj -scheme LifeOS -configuration "$configuration" \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$dd" build
codesign --verify --strict --deep "$bundle"
service="$bundle/Contents/XPCServices/LifeOSNetwork.xpc"
codesign --verify --strict "$service"
[[ "$(lipo -archs "$service/Contents/MacOS/LifeOSNetwork")" == arm64 ]]
[[ "$(plutil -extract CFBundleIdentifier raw "$service/Contents/Info.plist")" == dev.airanluo.LifeOS.Network ]]
checks="$(mktemp -d)"
trap 'rm -rf "$checks"' EXIT
codesign -d --entitlements - --xml "$bundle" > "$checks/app.plist"
codesign -d --entitlements - --xml "$service" > "$checks/network.plist"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$checks/app.plist")" == true ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.app-sandbox' "$checks/network.plist")" == true ]]
[[ "$(/usr/libexec/PlistBuddy -c 'Print :com.apple.security.network.client' "$checks/network.plist")" == true ]]
if /usr/libexec/PlistBuddy -c 'Print :com.apple.security.network.client' "$checks/app.plist" &>/dev/null ||
   grep -Eq 'com.apple.security.(files\.|application-groups|network.server|inherit)' "$checks/network.plist"; then
  echo "The app and the network service must keep separate sandbox capabilities." >&2
  exit 1
fi
case "$mode" in
  --build) echo "$bundle" ;;
  --debug) xcrun lldb -- "$binary" ;;
  --logs) /usr/bin/open -n "$bundle"; /usr/bin/log stream --info --style compact --predicate 'process == "LifeOS"' ;;
  --telemetry) /usr/bin/open -n "$bundle"; /usr/bin/log stream --info --style compact --predicate 'subsystem == "dev.airanluo.LifeOS"' ;;
  --verify) /usr/bin/open -n "$bundle"; sleep 3; pgrep -x LifeOS >/dev/null ;;
  run) /usr/bin/open -n "$bundle" ;;
esac

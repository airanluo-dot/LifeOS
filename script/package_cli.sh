#!/usr/bin/env bash
# Build a relocatable, ad-hoc signed CLI with the SwiftPM resource bundle.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  echo 'Requires Apple Silicon macOS and Xcode 27.' >&2
  exit 69
fi
version="$(awk '$1 == "MARKETING_VERSION" {print $3}' Configuration/LifeOS.xcconfig)"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]
name="LifeOS-$version-CLI-arm64"
mkdir -p dist
dist="$PWD/dist"
work="$(mktemp -d "$dist/.cli.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
# Never let Bundle.module fall back to an absolute path under the build tree.
# Use a disposable build directory and remove only this copy before validation.
build="$work/build"
swift build --scratch-path "$build" -c release --product lifeos
bin="$(swift build --scratch-path "$build" -c release --show-bin-path)"
package="$work/$name"
mkdir -p "$package/Examples/Control" "$package/Docs" "$package/Schemas" "$package/Tools"
ditto "$bin/lifeos" "$package/lifeos"
ditto "$bin/LifeOS_LifeCore.bundle" "$package/LifeOS_LifeCore.bundle"
rm -rf "$build"
cp Examples/Control/{Study,Document,ModelTool}.json "$package/Examples/Control/"
ditto Examples/Toolbox "$package/Examples/Toolbox"
cp Docs/{Providers,Exchange,Toolbox,ControlArchitecture,ControlCenter,ControlSDK,WorkflowEditor}.md "$package/Docs/"
cp Schemas/{control,tool}-v1.schema.json "$package/Schemas/"
cp Tools/verify_exchange.py "$package/Tools/"
cp CHANGELOG.md "$package/"
cp script/cli-guide.md "$package/README.md"
[[ "$(lipo -archs "$package/lifeos")" == arm64 ]]
codesign --force --sign - --identifier dev.airanluo.LifeOS.CLI "$package/lifeos"
ditto -c -k --keepParent "$package" "$work/$name.zip"
# Validate what the user will unzip rather than the build output.
ditto -x -k "$work/$name.zip" "$work/Expanded"
copy="$work/Expanded/$name"
codesign --verify --strict "$copy/lifeos"
find "$copy/LifeOS_LifeCore.bundle" -name trial.m4a | grep -q .
[[ "$("$copy/lifeos" --version)" == "LifeOS $version" ]]
for doc in "$copy"/Examples/Control/*.json; do
  "$copy/lifeos" control inspect "$doc" >/dev/null
  python3 -B "$copy/Tools/verify_exchange.py" "$doc"
done
(cd "$work/Expanded" && python3 -B "$OLDPWD/Tools/test_control.py" "$copy/lifeos")
python3 -B Tools/test_control_documents.py "$copy/lifeos"
python3 -B Tools/test_control_tool.py "$copy/lifeos"
mv -f "$work/$name.zip" "$dist/"
(cd "$dist" && shasum -a 256 "$name.zip" | tee "$name.zip.sha256")
echo "Verified $dist/$name.zip"

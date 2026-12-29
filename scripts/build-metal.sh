#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

mode="${1-release}"
if [[ $# -gt 2 || ( $# -eq 2 && "$2" != --embedded ) || ( "$mode" != debug && "$mode" != release ) ]]; then
    echo "Usage: scripts/build-metal.sh [debug|release] [--embedded]" >&2
    exit 2
fi
out=dist
if [[ "${2:-}" == --embedded ]]; then out=dist/embedded; fi
out="$out/metal"

build=(swift build --build-system swiftbuild --configuration "$mode")
"${build[@]}" --product ConductorMetal
"${build[@]}" --product conductorctl
"${build[@]}" --product ConductorHost
"${build[@]}" --product ConductorManagement
bin="$("${build[@]}" --show-bin-path)"

mkdir -p "$out"
stage="$(mktemp -d "$out"/.stage.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
app="$stage/Conductor.app"
dest="$out/Conductor.app"
mac="$app/Contents/MacOS"
resources="$app/Contents/Resources"
agents="$app/Contents/Library/LaunchAgents"
mkdir -p "$mac" "$resources" "$agents"

# Reuse version, minimum OS and privacy descriptions on a private copy.
id=local.conductor.metal
info="$app/Contents/Info.plist"
cp Resources/Info.plist "$info"
plutil -replace CFBundleName -string "Conductor" "$info"
plutil -replace CFBundleDisplayName -string "Conductor" "$info"
plutil -replace CFBundleIdentifier -string "$id" "$info"
plutil -replace CFBundleExecutable -string ConductorMetal "$info"
plutil -lint "$info"
for key in CFBundleName CFBundleDisplayName; do
    [[ "$(plutil -extract "$key" raw "$info")" == Conductor ]]
done

menu="$id.menu.plist"
plutil -lint "Resources/LaunchAgents/$menu"
cp "Resources/LaunchAgents/$menu" "$agents/"
cp "$bin/ConductorMetal" "$bin/conductorctl" "$bin/ConductorHost" "$bin/ConductorManagement" "$mac/"
ditto "$bin/SwiftMath_SwiftMath.bundle" "$resources/SwiftMath_SwiftMath.bundle"
cp .build/checkouts/SwiftMath/LICENSE "$resources/SwiftMath-LICENSE.txt"
ditto "$bin/Conductor_ConductorCore.bundle" "$resources/Conductor_ConductorCore.bundle"
swift scripts/AppIcon.swift "$stage/Conductor.iconset"
iconutil -c icns -o "$resources/Conductor.icns" "$stage/Conductor.iconset"

for executable in "$mac/ConductorMetal" "$mac/conductorctl" "$mac/ConductorHost" "$mac/ConductorManagement"; do
    links="$(otool -L "$executable")"
    if grep -q '/SwiftUI.framework/' <<< "$links"; then
        echo "Unexpected SwiftUI dependency in $executable" >&2
        exit 1
    fi
done

identity="${CODE_SIGN_IDENTITY:--}"
scripts/package-codex-bridge.sh "$app" "$identity"
codesign --force --sign "$identity" --identifier "$id.cli" "$mac/conductorctl"
codesign --force --sign "$identity" --identifier "$id.host" "$mac/ConductorHost"
codesign --force --sign "$identity" --identifier "$id.management" "$mac/ConductorManagement"
codesign --force --sign "$identity" "$app"
for tool in conductorctl ConductorHost ConductorManagement; do
    codesign --verify --strict "$mac/$tool"
done
codesign --verify --deep --strict "$app"

if [[ -e "$dest" || -L "$dest" ]]; then
    if [[ -L "$dest" || "$(plutil -extract CFBundleIdentifier raw "$dest/Contents/Info.plist")" != "$id" ]]; then
        echo "Refusing to replace unrelated bundle at $dest" >&2
        exit 1
    fi
    mv "$dest" "$stage/previous.app"
fi
if ! mv "$app" "$dest"; then
    if [[ -d "$stage/previous.app" ]]; then
        mv "$stage/previous.app" "$dest" || trap - EXIT
    fi
    exit 1
fi
echo "Built $(pwd)/$dest"

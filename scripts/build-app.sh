#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-release}"
if [[ $# -gt 2 || ( $# -eq 2 && "$2" != --embedded ) || ( "$mode" != debug && "$mode" != release ) ]]; then
    echo "Usage: scripts/build-app.sh [debug|release] [--embedded]" >&2
    exit 2
fi
out=dist
if [[ "${2:-}" == --embedded ]]; then out=dist/embedded; fi
swift build --build-system swiftbuild --configuration "$mode"
bin="$(swift build --build-system swiftbuild --configuration "$mode" --show-bin-path)"
mkdir -p "$out"
stage="$(mktemp -d .build/bundle.XXXXXX)"
app="$stage/Conductor.app"
mac="$app/Contents/MacOS"
resources="$app/Contents/Resources"
agents="$app/Contents/Library/LaunchAgents"
menu="local.conductor.desktop.menu.plist"
mkdir -p "$mac" "$resources" "$agents"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp "$bin/Conductor" "$bin/ConductorHost" "$bin/ConductorManagement" "$bin/conductorctl" "$mac/"
plutil -lint "Resources/LaunchAgents/$menu"
cp "Resources/LaunchAgents/$menu" "$agents/"
ditto "$bin/SwiftMath_SwiftMath.bundle" "$resources/SwiftMath_SwiftMath.bundle"
ditto "$bin/Conductor_ConductorCore.bundle" "$resources/Conductor_ConductorCore.bundle"
cp .build/checkouts/SwiftMath/LICENSE "$resources/SwiftMath-LICENSE.txt"
swift scripts/AppIcon.swift "$stage/Conductor.iconset"
iconutil -c icns -o "$resources/Conductor.icns" "$stage/Conductor.iconset"
# Seal each nested executable before the outer app. By default use local
# ad-hoc signatures, or supply one signing identity for the entire bundle.
identity="${CODE_SIGN_IDENTITY:--}"
if [[ "${2:-}" == --embedded ]]; then
    scripts/package-codex-bridge.sh "$app" "$mode" "$identity"
fi
codesign --force --sign "$identity" --identifier local.conductor.desktop.cli "$mac/conductorctl"
codesign --force --sign "$identity" --identifier local.conductor.desktop.host "$mac/ConductorHost"
codesign --force --sign "$identity" --identifier local.conductor.desktop.management "$mac/ConductorManagement"
codesign --force --sign "$identity" "$app"
for tool in conductorctl ConductorHost ConductorManagement; do
    codesign --verify --strict "$mac/$tool"
done
codesign --verify --deep --strict "$app"
if [ -e "$out/Conductor.app" ]; then
    test "$(plutil -extract CFBundleIdentifier raw "$out/Conductor.app/Contents/Info.plist")" = "local.conductor.desktop"
    mv "$out/Conductor.app" "$stage/previous.app"
fi
mv "$app" "$out/Conductor.app"
echo "Built $(pwd)/$out/Conductor.app"

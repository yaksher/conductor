#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-release}"
case "$mode" in
    release|debug) ;;
    *) echo "Usage: scripts/build-app.sh [debug|release]" >&2; exit 2 ;;
esac
swift build --build-system swiftbuild --configuration "$mode"
bin="$(swift build --build-system swiftbuild --configuration "$mode" --show-bin-path)"
mkdir -p dist
stage="$(mktemp -d .build/bundle.XXXXXX)"
app="$stage/Conductor.app"
mac="$app/Contents/MacOS"
resources="$app/Contents/Resources"
mkdir -p "$mac" "$resources"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp "$bin/Conductor" "$bin/conductorctl" "$mac/"
ditto "$bin/SwiftMath_SwiftMath.bundle" "$resources/SwiftMath_SwiftMath.bundle"
ditto "$bin/Conductor_ConductorCore.bundle" "$resources/Conductor_ConductorCore.bundle"
cp .build/checkouts/SwiftMath/LICENSE "$resources/SwiftMath-LICENSE.txt"
swift scripts/AppIcon.swift "$stage/Conductor.iconset"
iconutil -c icns -o "$resources/Conductor.icns" "$stage/Conductor.iconset"
codesign --force --sign - "$mac/conductorctl"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
if [ -e dist/Conductor.app ]; then
    test "$(plutil -extract CFBundleIdentifier raw dist/Conductor.app/Contents/Info.plist)" = "local.conductor.desktop"
    mv dist/Conductor.app "$stage/previous.app"
fi
mv "$app" dist/Conductor.app
echo "Built $(pwd)/dist/Conductor.app"

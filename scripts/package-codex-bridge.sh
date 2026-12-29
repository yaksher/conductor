#!/bin/bash
# Both Swift configurations share the optimized pinned Rust build.
set -euo pipefail
app="$1"
mode=release
identity="$2"
bridge=".build/codex-bridge/$mode"
scripts/build-codex-bridge.sh "$bridge" "$mode"
frameworks="$app/Contents/Frameworks"
mkdir -p "$frameworks"
for file in libconductor_codex.dylib conductor-codex-helper; do
    install -m 755 "$bridge/$file" "$frameworks/$file"
    codesign --force --sign "$identity" "$frameworks/$file"
    codesign --verify --strict "$frameworks/$file"
done
cp Native/CodexBridge/LICENSE "$app/Contents/Resources/Codex-LICENSE.txt"
cp Native/CodexBridge/NOTICE "$app/Contents/Resources/Codex-NOTICE.txt"

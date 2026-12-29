#!/bin/bash
# Shared by both staged app builds. The default bundles do not need Rust.
set -euo pipefail
app="$1"
mode="$2"
identity="$3"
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

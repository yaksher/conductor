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
# InstallContext resolves this sibling of current_exe(), independently of
# the argv0 sandbox helper beside the dylib in Frameworks.
host="$app/Contents/MacOS/codex-code-mode-host"
install -m 755 "$bridge/codex-code-mode-host" "$host"
codesign --force --sign "$identity" "$host"
codesign --verify --strict "$host"
cp Native/CodexBridge/LICENSE "$app/Contents/Resources/Codex-LICENSE.txt"
cp Native/CodexBridge/NOTICE "$app/Contents/Resources/Codex-NOTICE.txt"

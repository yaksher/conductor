#!/bin/bash
# Build the tagged workspace with its own patches, workspace deps and lockfile.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BRIDGE="$ROOT/Native/CodexBridge"
OUT="${1:-$ROOT/.build/codex-bridge}"
mode="${2:-debug}"
case "$mode" in
    debug) profile=dev ;;
    release) profile=release ;;
    *) echo "Expected debug or release" >&2; exit 2 ;;
esac
CACHE="${CONDUCTOR_CODEX_CACHE:-$HOME/Library/Caches/Conductor/codex-bridge}/rust-v0.178.0"
SHA=44a68c4466567396139c47c29b8e7f254f19eaf442e989246f3d06396720410a
mkdir -p "$CACHE" "$OUT"
OUT="$(cd "$OUT" && pwd)"
cd "$CACHE"
if ! mkdir .building; then
    echo "Codex bridge cache in use ($PWD/.building)" >&2
    exit 1
fi
LOCKDIR="$PWD/.building"
trap 'rmdir "$LOCKDIR"' EXIT
if [[ ! -f source.tar.gz ]]; then
    curl -fLsS --retry 3 https://codeload.github.com/openai/codex/tar.gz/refs/tags/rust-v0.178.0 -o source.part
    echo "$SHA  source.part" | shasum -a 256 -c -
    mv source.part source.tar.gz
fi
echo "$SHA  source.tar.gz" | shasum -a 256 -c -
# Keep source mtimes stable for incremental rebuilds across worktrees.
STAGE="$(cat "$BRIDGE"/{bootstrap.rs,local.rs,transport.patch,embedded.patch} "$ROOT/scripts/build-codex-bridge.sh" | shasum -a 256)"
WORKSPACE=codex-rust-v0.178.0/codex-rs
if [[ ! -f "$WORKSPACE/.stage" || "$(cat "$WORKSPACE/.stage")" != "$STAGE" ]]; then
tar xzf source.tar.gz
cd "$WORKSPACE"
patch -p1 < "$BRIDGE/transport.patch"
patch -p1 < "$BRIDGE/embedded.patch"
cat "$BRIDGE/local.rs" >> exec-server/src/environment_bootstrap.rs
cat "$BRIDGE/bootstrap.rs" >> app-server/src/in_process.rs
mkdir -p conductor-codex/src
# Release CI bumps workspace.package.version but leaves the local lock entries
# at 0.0.0. Only local packages and our new workspace member change.
sed -i '' '/^members = \[$/a\
    "conductor-codex",
' Cargo.toml
sed -i '' 's/^version = "0.0.0"$/version = "0.178.0"/' Cargo.lock
cat >> Cargo.lock <<'LOCK'

[[package]]
name = "conductor-codex"
version = "0.1.0"
dependencies = [
 "codex-app-server",
 "codex-app-server-protocol",
 "codex-arg0",
 "futures",
 "libc",
 "serde_json",
 "tokio",
]
LOCK
echo "$STAGE" > .stage
else
    cd "$WORKSPACE"
fi
for file in Cargo.toml src/{lib,ffi,helper}.rs; do
    cmp -s "$BRIDGE/$file" "conductor-codex/$file" || cp "$BRIDGE/$file" "conductor-codex/$file"
done
export CARGO_TARGET_DIR="$PWD/target"
export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_DEV_PANIC=unwind
export CARGO_PROFILE_RELEASE_DEBUG=0 CARGO_PROFILE_RELEASE_PANIC=unwind
export CARGO_PROFILE_RELEASE_LTO=thin CARGO_PROFILE_RELEASE_STRIP=symbols
export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=4 CARGO_PROFILE_RELEASE_OPT_LEVEL=2
cargo +stable build --profile "$profile" --locked -p conductor-codex --lib --bin conductor-codex-helper
# Separate invocation keeps the V8 host's Cargo features out of the engine.
"$ROOT/scripts/build-code-mode-host.sh" "$profile"
for file in libconductor_codex.dylib conductor-codex-helper codex-code-mode-host; do
    install -m 755 "$CARGO_TARGET_DIR/$mode/$file" "$OUT/$file"
done

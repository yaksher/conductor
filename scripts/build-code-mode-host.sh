#!/bin/bash
# Called from the staged Codex workspace with the bridge's Cargo profile.
set -euo pipefail
profile="$1"
target="$(rustc +stable -vV | awk '/^host:/ {print $2}')"
# Follow the pinned workspace's .github/actions/setup-rusty-v8. The OpenAI
# fork needs its matching sandbox-enabled archive and generated bindings.
version=152.2.0
base="https://github.com/openai/codex/releases/download/rusty-v8-v$version"
suffix="ptrcomp_sandbox_release_$target"
manifest="rusty_v8_$suffix.sha256"
archive="librusty_v8_$suffix.a.gz"
binding="src_binding_$suffix.rs"
trusted="$PWD/../third_party/v8/rusty_v8_${version//./_}_release_manifests.sha256"
artifacts="$CARGO_TARGET_DIR/rusty-v8/$version"
mkdir -p "$artifacts"
(
    cd "$artifacts"
    download() {
        if [[ ! -f "$1" ]]; then
            curl -qfsSL --retry 3 "$base/$1?cache_bust=$(date +%s)" -o "$1.part"
            mv "$1.part" "$1"
        fi
    }
    download "$manifest"
    grep -F "  $manifest" "$trusted" | shasum -a 256 -c -
    download "$archive"
    download "$binding"
    for file in "$archive" "$binding"; do
        grep -F "  $file" "$manifest" | shasum -a 256 -c -
    done
)
export RUSTY_V8_ARCHIVE="$artifacts/$archive"
export RUSTY_V8_SRC_BINDING_PATH="$artifacts/$binding"
cargo +stable build --profile "$profile" --locked -p codex-code-mode-host --bin codex-code-mode-host

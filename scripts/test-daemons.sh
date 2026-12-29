#!/bin/bash
# Exercise production IPC with temporary clients. Never register a login item.
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-release}"
case "$mode" in
    release|debug) ;;
    *) echo "Usage: scripts/test-daemons.sh [debug|release] [app path] [--offline|--paired]" >&2; exit 2 ;;
esac
source_app="${2:-dist/Conductor.app}"
if [[ $# -gt 3 || ( $# -eq 3 && "$3" != --offline && "$3" != --paired ) ]]; then
    echo "Expected --offline or --paired as the optional third argument" >&2
    exit 2
fi
codesign --verify --deep --strict "$source_app"
identifier="$(plutil -extract CFBundleIdentifier raw "$source_app/Contents/Info.plist")"
executable="$(plutil -extract CFBundleExecutable raw "$source_app/Contents/Info.plist")"
case "$identifier/$executable" in
    local.conductor.desktop/Conductor|local.conductor.metal/ConductorMetal) ;;
    *) echo "Unexpected Conductor bundle identity" >&2; exit 1 ;;
esac
bin="$(swift build --build-system swiftbuild --configuration "$mode" --show-bin-path)"
if [[ ! -f "$bin/ConductorCore.o" ]]; then
    echo "Build the matching bundle first with scripts/build-app.sh or scripts/build-metal.sh ($mode)" >&2
    exit 1
fi
umask 077
fixture="$(mktemp -d /private/tmp/conductor-smoke.XXXXXX)"
cleanup() {
    touch "$fixture/stop-menu"
    rm -rf "$fixture"
}
trap cleanup EXIT
app="$fixture/Conductor.app"
if [[ "${3:-}" == --paired ]]; then
    mkdir "$fixture/metal"
    if [[ "$executable" == ConductorMetal ]]; then
        app="$fixture/metal/Conductor.app"
        other="$fixture/Conductor.app"
        other_source="$(dirname "$(dirname "$source_app")")/Conductor.app"
        other_executable=Conductor
    else
        other="$fixture/metal/Conductor.app"
        other_source="$(dirname "$source_app")/metal/Conductor.app"
        other_executable=ConductorMetal
    fi
    codesign --verify --deep --strict "$other_source"
    [[ "$(plutil -extract CFBundleExecutable raw "$other_source/Contents/Info.plist")" == "$other_executable" ]]
    for bundle in "$source_app" "$other_source"; do
        [[ "$(plutil -extract ConductorSharedHostVersion raw "$bundle/Contents/Info.plist")" == 1 ]]
    done
    cp -cR "$other_source" "$other"
fi
mac="$app/Contents/MacOS"
cp -cR "$source_app" "$app"
mkdir "$fixture/tmp" "$fixture/codex"
# Empty environment also drops inherited agent credentials and local Git overrides.
isolated() {
    env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$fixture" CFFIXED_USER_HOME="$fixture" \
        CONDUCTOR_PROBE_MODE="$probe_mode" \
        CODEX_HOME="$fixture/codex" TMPDIR="$fixture/tmp/" GIT_CONFIG_NOSYSTEM=1 "$@"
}
probe_mode="${3:-loopback}"
# Exercise the signed production client in an empty file-only login home.
printf 'cli_auth_credentials_store = "file"\n[analytics]\nenabled = false\n' > "$fixture/codex/config.toml"
check_engine() {
    local log="$fixture/doctor.log"
    if (cd "$fixture" && isolated HTTP_PROXY=http://127.0.0.1:1 HTTPS_PROXY=http://127.0.0.1:1 \
        "$@" "$mac/conductorctl" doctor) > "$log" 2>&1; then
        echo "Expected an isolated signed-out account" >&2
        exit 1
    fi
    grep -q "Codex app server connected" "$log"
    grep -q "ChatGPT login required" "$log"
}
check_engine
check_engine CONDUCTOR_CODEX_BACKEND=stdio
echo "Bundled engine initialized with default and stale backend settings"
isolated git init -q -b main "$fixture/project"
isolated git -C "$fixture/project" -c user.name=Smoke -c user.email=smoke@example.invalid \
    commit --quiet --allow-empty -m "Disposable project"

# Use a copy so the real app's signature, launch agent and binaries are untouched.
swiftc -parse-as-library -I "$bin" "$bin/ConductorCore.o" scripts/DaemonProbe.swift scripts/DaemonPairProbe.swift -o "$mac/$executable"
mv "$mac/ConductorManagement" "$fixture/original-management"
swiftc -I "$bin" "$bin/ConductorCore.o" Sources/ConductorManagement/main.swift \
    scripts/DaemonProbeMenu.swift -o "$mac/ConductorManagement"
codesign -f -s - -i "$identifier.management" "$mac/ConductorManagement"
codesign -f -s - "$app"
codesign --verify --deep --strict "$app"
if [[ "$probe_mode" == --paired ]]; then
    second="$other/Contents/MacOS/$other_executable"
    cp "$mac/$executable" "$second"
    codesign -f -s - "$other"
    codesign --verify --deep --strict "$other"
    isolated "$mac/$executable" pair "$second"
    echo "Paired daemon lifecycle passed with $executable first"
    exit 0
fi
isolated "$mac/$executable" host
# Wait beyond the grace period with only a menu lease.
sleep 7
isolated "$mac/$executable" reconnect

# Also exercise the exact bundled pair without the menu fixture.
mv -f "$fixture/original-management" "$mac/ConductorManagement"
codesign -f -s - "$app"
codesign --verify --deep --strict "$app"
# A stale launch setting must not downgrade either cold-started helper.
isolated CONDUCTOR_CODEX_BACKEND=stdio "$mac/$executable" restart
echo "Daemon lifecycle passed"

#!/bin/bash
# Exercise production IPC with temporary clients. Never register a login item.
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-release}"
case "$mode" in
    release|debug) ;;
    *) echo "Usage: scripts/test-daemons.sh [debug|release] [app path]" >&2; exit 2 ;;
esac
source_app="${2:-dist/Conductor.app}"
codesign --verify --deep --strict "$source_app"
bin="$(swift build --build-system swiftbuild --configuration "$mode" --show-bin-path)"
if [[ ! -f "$bin/ConductorCore.o" ]]; then
    echo "Build the matching bundle first with scripts/build-app.sh $mode" >&2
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
mac="$app/Contents/MacOS"
ditto "$source_app" "$app"
mkdir "$fixture/tmp" "$fixture/codex"
# Empty environment also drops inherited agent credentials and local Git overrides.
isolated() {
    env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin HOME="$fixture" CFFIXED_USER_HOME="$fixture" \
        CONDUCTOR_CODEX_BACKEND="${CONDUCTOR_CODEX_BACKEND:-stdio}" CODEX_HOME="$fixture/codex" TMPDIR="$fixture/tmp/" GIT_CONFIG_NOSYSTEM=1 "$@"
}
isolated git init -q -b main "$fixture/project"
isolated git -C "$fixture/project" -c user.name=Smoke -c user.email=smoke@example.invalid \
    commit --quiet --allow-empty -m "Disposable project"

# Use a copy so the real app's signature, launch agent and binaries are untouched.
swiftc -parse-as-library -I "$bin" "$bin/ConductorCore.o" scripts/DaemonProbe.swift -o "$mac/Conductor"
mv "$mac/ConductorManagement" "$fixture/original-management"
swiftc -I "$bin" "$bin/ConductorCore.o" Sources/ConductorManagement/main.swift \
    scripts/DaemonProbeMenu.swift -o "$mac/ConductorManagement"
codesign -f -s - -i local.conductor.desktop.management "$mac/ConductorManagement"
codesign -f -s - "$app"
codesign --verify --deep --strict "$app"
isolated "$mac/Conductor" host
# Wait beyond the grace period with only a menu lease.
sleep 7
isolated "$mac/Conductor" reconnect

# Also exercise the exact bundled pair without the menu fixture.
mv -f "$fixture/original-management" "$mac/ConductorManagement"
codesign -f -s - "$app"
codesign --verify --deep --strict "$app"
isolated "$mac/Conductor" restart
echo "Daemon lifecycle passed"

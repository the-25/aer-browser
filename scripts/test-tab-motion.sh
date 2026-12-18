#!/bin/bash
set -euo pipefail
# Native fixtures run serially through exec_command with require_escalated.
# The caller coordinates a Sources/ freeze throughout compilation.
AER_MOTION_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_MOTION_ROOT"
AER_MOTION_MODE="${1:-}"
case "$AER_MOTION_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_MOTION_APP="$AER_MOTION_ROOT/.build/tests/TabMotionTests.app"
AER_MOTION_BINARY="$AER_MOTION_APP/Contents/MacOS/tab-motion-checks"
if [[ "$AER_MOTION_MODE" != --run-only ]]; then
    mkdir -p "$AER_MOTION_APP/Contents/MacOS" .build/tab-motion-module-cache
    cp Resources/Info.plist "$AER_MOTION_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_MOTION_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-motion-tests' "$AER_MOTION_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer tab motion checks' "$AER_MOTION_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-motion-checks' "$AER_MOTION_APP/Contents/Info.plist"
    AER_MOTION_SOURCES=()
    while IFS= read -r AER_MOTION_SOURCE; do AER_MOTION_SOURCES+=("$AER_MOTION_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/tab-motion-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_MOTION_SOURCES[@]}" Tests/TabMotionTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_MOTION_BINARY"
fi
if [[ "$AER_MOTION_MODE" != --compile-only ]]; then
    if [[ ! -x "$AER_MOTION_BINARY" ]]; then echo "FAIL: Compile tab motion checks before --run-only" >&2; exit 1; fi
    AER_MOTION_PORT_FILE="$(mktemp "$AER_MOTION_ROOT/.build/tests/tab-motion-port.XXXXXX")"
    python3 Tests/site_icon_persistence_server.py "$AER_MOTION_PORT_FILE" > .build/tests/tab-motion-server.log 2>&1 &
    AER_MOTION_SERVER_PID=$!
    cleanup_motion_fixture() {
        kill "$AER_MOTION_SERVER_PID" 2>/dev/null || true
        wait "$AER_MOTION_SERVER_PID" 2>/dev/null || true
        rm -f "$AER_MOTION_PORT_FILE"
    }
    trap cleanup_motion_fixture EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    for _ in $(seq 1 50); do
        [[ ! -s "$AER_MOTION_PORT_FILE" ]] || break
        kill -0 "$AER_MOTION_SERVER_PID" 2>/dev/null || break
        sleep 0.1
    done
    [[ -s "$AER_MOTION_PORT_FILE" ]] || { echo "FAIL: loopback tab motion fixture did not start" >&2; exit 1; }
    AER_MOTION_ICON_PORT="$(cat "$AER_MOTION_PORT_FILE")" "$AER_MOTION_BINARY"
fi

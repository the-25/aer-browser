#!/bin/bash
set -euo pipefail
# Run native fixtures through exec_command with sandbox_permissions=require_escalated.
# Keep Sources frozen during compilation and run native GUI fixtures serially.
AER_CONTROLS_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_CONTROLS_ROOT"
AER_CONTROLS_MODE="${1:-}"
case "$AER_CONTROLS_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_CONTROLS_APP="$AER_CONTROLS_ROOT/.build/tests/TabDragNativeControlsTests.app"
AER_CONTROLS_BINARY="$AER_CONTROLS_APP/Contents/MacOS/tab-drag-native-controls-checks"
if [[ "$AER_CONTROLS_MODE" != --run-only ]]; then
    mkdir -p "$AER_CONTROLS_APP/Contents/MacOS" .build/tab-native-controls-module-cache
    cp Resources/Info.plist "$AER_CONTROLS_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_CONTROLS_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-drag-native-controls-tests' "$AER_CONTROLS_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer tab native control checks' "$AER_CONTROLS_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-drag-native-controls-checks' "$AER_CONTROLS_APP/Contents/Info.plist"
    AER_CONTROLS_SOURCES=()
    while IFS= read -r AER_CONTROLS_SOURCE; do AER_CONTROLS_SOURCES+=("$AER_CONTROLS_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/tab-native-controls-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_CONTROLS_SOURCES[@]}" Tests/TabDragNativeControlsTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_CONTROLS_BINARY"
fi
if [[ "$AER_CONTROLS_MODE" != --compile-only ]]; then
    if [[ ! -x "$AER_CONTROLS_BINARY" ]]; then echo "FAIL: Compile native control checks before --run-only" >&2; exit 1; fi
    "$AER_CONTROLS_BINARY"
fi

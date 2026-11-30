#!/bin/bash
set -euo pipefail
# Run native fixtures through exec_command with sandbox_permissions=require_escalated.
# Keep Sources frozen during compilation and run native GUI fixtures serially.
AER_TRACKING_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_TRACKING_ROOT"
AER_TRACKING_MODE="${1:-}"
case "$AER_TRACKING_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_TRACKING_APP="$AER_TRACKING_ROOT/.build/tests/TabDragTrackingTests.app"
AER_TRACKING_BINARY="$AER_TRACKING_APP/Contents/MacOS/tab-drag-tracking-checks"
if [[ "$AER_TRACKING_MODE" != --run-only ]]; then
    mkdir -p "$AER_TRACKING_APP/Contents/MacOS" .build/tab-tracking-module-cache
    cp Resources/Info.plist "$AER_TRACKING_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_TRACKING_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-drag-tracking-tests' "$AER_TRACKING_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer tab drag tracking checks' "$AER_TRACKING_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-drag-tracking-checks' "$AER_TRACKING_APP/Contents/Info.plist"
    AER_TRACKING_SOURCES=()
    while IFS= read -r AER_TRACKING_SOURCE; do AER_TRACKING_SOURCES+=("$AER_TRACKING_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/tab-tracking-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_TRACKING_SOURCES[@]}" Tests/TabDragTrackingTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_TRACKING_BINARY"
fi
if [[ "$AER_TRACKING_MODE" != --compile-only ]]; then
    if [[ ! -x "$AER_TRACKING_BINARY" ]]; then echo "FAIL: Compile tracking checks before --run-only" >&2; exit 1; fi
    "$AER_TRACKING_BINARY"
fi

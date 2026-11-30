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
    "$AER_MOTION_BINARY"
fi

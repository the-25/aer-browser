#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_GAP_MODE="${1:-}"
case "$AER_GAP_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_GAP_APP="$AER_ROOT/.build/tests/TabInsertionGapTests.app"
AER_GAP_BINARY="$AER_GAP_APP/Contents/MacOS/tab-insertion-gap-checks"
if [[ "$AER_GAP_MODE" != --run-only ]]; then
    mkdir -p "$AER_GAP_APP/Contents/MacOS" .build/tab-gap-module-cache
    cp Resources/Info.plist "$AER_GAP_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_GAP_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-insertion-gap-tests' "$AER_GAP_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer tab insertion gap checks' "$AER_GAP_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-insertion-gap-checks' "$AER_GAP_APP/Contents/Info.plist"
    AER_GAP_SOURCES=()
    while IFS= read -r AER_GAP_SOURCE; do AER_GAP_SOURCES+=("$AER_GAP_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/tab-gap-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_GAP_SOURCES[@]}" Tests/TabInsertionGapTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_GAP_BINARY"
fi
if [[ "$AER_GAP_MODE" != --compile-only ]]; then "$AER_GAP_BINARY"; fi

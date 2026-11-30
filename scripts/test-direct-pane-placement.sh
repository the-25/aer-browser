#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_DIRECT_PANE_MODE="${1:-}"
case "$AER_DIRECT_PANE_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_DIRECT_PANE_APP="$AER_ROOT/.build/tests/DirectPanePlacementTests.app"
AER_DIRECT_PANE_BINARY="$AER_DIRECT_PANE_APP/Contents/MacOS/direct-pane-placement-checks"
if [[ "$AER_DIRECT_PANE_MODE" != --run-only ]]; then
    mkdir -p "$AER_DIRECT_PANE_APP/Contents/MacOS" .build/module-cache
    cp Resources/Info.plist "$AER_DIRECT_PANE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_DIRECT_PANE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.direct-pane-placement-tests' "$AER_DIRECT_PANE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer direct pane placement checks' "$AER_DIRECT_PANE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable direct-pane-placement-checks' "$AER_DIRECT_PANE_APP/Contents/Info.plist"
    AER_DIRECT_PANE_SOURCES=()
    while IFS= read -r AER_DIRECT_PANE_SOURCE; do AER_DIRECT_PANE_SOURCES+=("$AER_DIRECT_PANE_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING \
        -module-cache-path .build/module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_DIRECT_PANE_SOURCES[@]}" Tests/DirectPanePlacementTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_DIRECT_PANE_BINARY"
fi
if [[ "$AER_DIRECT_PANE_MODE" != --compile-only ]]; then "$AER_DIRECT_PANE_BINARY"; fi

#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_RELEASE_MODE="${1:-}"
case "$AER_RELEASE_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_RELEASE_APP="$AER_ROOT/.build/tests/TabDropReleaseTests.app"
AER_RELEASE_BINARY="$AER_RELEASE_APP/Contents/MacOS/tab-drop-release-checks"
if [[ "$AER_RELEASE_MODE" != --run-only ]]; then
    mkdir -p "$AER_RELEASE_APP/Contents/MacOS" .build/tab-release-module-cache
    cp Resources/Info.plist "$AER_RELEASE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_RELEASE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-drop-release-tests' "$AER_RELEASE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer tab drop release checks' "$AER_RELEASE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-drop-release-checks' "$AER_RELEASE_APP/Contents/Info.plist"
    AER_RELEASE_SOURCES=()
    while IFS= read -r AER_RELEASE_SOURCE; do AER_RELEASE_SOURCES+=("$AER_RELEASE_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/tab-release-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_RELEASE_SOURCES[@]}" Tests/TabDropReleaseTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_RELEASE_BINARY"
fi
if [[ "$AER_RELEASE_MODE" != --compile-only ]]; then "$AER_RELEASE_BINARY"; fi

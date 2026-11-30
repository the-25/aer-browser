#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_PANE_ANIM_MODE="${1:-}"
case "$AER_PANE_ANIM_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_PANE_ANIM_APP="$AER_ROOT/.build/tests/SplitPaneAnimationTests.app"
AER_PANE_ANIM_BINARY="$AER_PANE_ANIM_APP/Contents/MacOS/pane-animation-checks"
if [[ "$AER_PANE_ANIM_MODE" != --run-only ]]; then
    mkdir -p "$AER_PANE_ANIM_APP/Contents/MacOS" .build/module-cache
    cp Resources/Info.plist "$AER_PANE_ANIM_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_PANE_ANIM_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.pane-animation-tests' "$AER_PANE_ANIM_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer pane animation checks' "$AER_PANE_ANIM_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable pane-animation-checks' "$AER_PANE_ANIM_APP/Contents/Info.plist"
    AER_PANE_ANIM_SOURCES=()
    while IFS= read -r AER_PANE_ANIM_SOURCE; do AER_PANE_ANIM_SOURCES+=("$AER_PANE_ANIM_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_PANE_ANIM_SOURCES[@]}" Tests/SplitPaneAnimationTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_PANE_ANIM_BINARY"
fi
if [[ "$AER_PANE_ANIM_MODE" != --compile-only ]]; then "$AER_PANE_ANIM_BINARY"; fi

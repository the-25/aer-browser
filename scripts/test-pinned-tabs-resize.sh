#!/bin/bash
set -euo pipefail
# Native AppKit fixtures run serially with require_escalated. The caller
# coordinates a shared Sources/ freeze for the entire compilation.
AER_PIN_RESIZE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_PIN_RESIZE_ROOT"
AER_PIN_RESIZE_MODE="${1:-}"
case "$AER_PIN_RESIZE_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_PIN_RESIZE_APP="$AER_PIN_RESIZE_ROOT/.build/tests/PinnedTabsResizeTests.app"
AER_PIN_RESIZE_BINARY="$AER_PIN_RESIZE_APP/Contents/MacOS/pinned-tabs-resize-checks"
if [[ "$AER_PIN_RESIZE_MODE" != --run-only ]]; then
    AER_ROOT="$AER_PIN_RESIZE_ROOT"
    source "$AER_PIN_RESIZE_ROOT/scripts/toolchain.sh"
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p "$AER_PIN_RESIZE_APP/Contents/MacOS" .build/pinned-tabs-resize-module-cache
    cp Resources/Info.plist "$AER_PIN_RESIZE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_PIN_RESIZE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.pinned-tabs-resize-tests' "$AER_PIN_RESIZE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer pinned divider checks' "$AER_PIN_RESIZE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable pinned-tabs-resize-checks' "$AER_PIN_RESIZE_APP/Contents/Info.plist"
    AER_PIN_RESIZE_SOURCES=()
    while IFS= read -r AER_PIN_RESIZE_SOURCE; do AER_PIN_RESIZE_SOURCES+=("$AER_PIN_RESIZE_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/pinned-tabs-resize-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_PIN_RESIZE_SOURCES[@]}" Tests/PinnedTabsResizeTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_PIN_RESIZE_BINARY"
fi
if [[ "$AER_PIN_RESIZE_MODE" != --compile-only ]]; then
    if [[ ! -x "$AER_PIN_RESIZE_BINARY" ]]; then echo "FAIL: Compile pinned divider checks before --run-only" >&2; exit 1; fi
    "$AER_PIN_RESIZE_BINARY"
fi

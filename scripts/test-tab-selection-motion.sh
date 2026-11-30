#!/bin/bash
set -euo pipefail
# Native execution must be serialized through exec_command with require_escalated.
# The caller coordinates a Sources/ freeze throughout compilation.
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_SELECTION_MODE="${1:-}"
case "$AER_SELECTION_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_SELECTION_APP="$AER_ROOT/.build/tests/TabSelectionMotionTests.app"
AER_SELECTION_BINARY="$AER_SELECTION_APP/Contents/MacOS/tab-selection-motion-checks"
if [[ "$AER_SELECTION_MODE" != --run-only ]]; then
    source "$AER_ROOT/scripts/toolchain.sh"
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p "$AER_SELECTION_APP/Contents/MacOS" .build/tab-selection-motion-module-cache
    cp Resources/Info.plist "$AER_SELECTION_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_SELECTION_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-selection-motion-tests' "$AER_SELECTION_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer tab selection motion checks' "$AER_SELECTION_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-selection-motion-checks' "$AER_SELECTION_APP/Contents/Info.plist"
    AER_SELECTION_SOURCES=()
    while IFS= read -r AER_SELECTION_SOURCE; do AER_SELECTION_SOURCES+=("$AER_SELECTION_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/tab-selection-motion-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_SELECTION_SOURCES[@]}" Tests/TabSelectionMotionTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_SELECTION_BINARY"
fi
if [[ "$AER_SELECTION_MODE" != --compile-only ]]; then
    if [[ ! -x "$AER_SELECTION_BINARY" ]]; then echo "FAIL: Compile selection motion checks before --run-only" >&2; exit 1; fi
    "$AER_SELECTION_BINARY"
fi

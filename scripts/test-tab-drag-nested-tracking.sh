#!/bin/bash
set -euo pipefail
# Run native fixtures through exec_command with sandbox_permissions=require_escalated.
# Keep Sources frozen during compilation and run native GUI fixtures serially.
AER_NESTED_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_NESTED_ROOT"
AER_NESTED_MODE="${1:-}"
AER_NESTED_ARGS=()
if [[ "${2:-}" == --release-displacement ]]; then AER_NESTED_ARGS+=(--release-displacement); fi
case "$AER_NESTED_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only] [--release-displacement]" >&2; exit 2 ;;
esac
AER_NESTED_APP="$AER_NESTED_ROOT/.build/tests/TabDragNestedTrackingTests.app"
AER_NESTED_BINARY="$AER_NESTED_APP/Contents/MacOS/tab-drag-nested-tracking-checks"
if [[ "$AER_NESTED_MODE" != --run-only ]]; then
    mkdir -p "$AER_NESTED_APP/Contents/MacOS" .build/tab-nested-tracking-module-cache
    cp Resources/Info.plist "$AER_NESTED_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_NESTED_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-drag-nested-tracking-tests' "$AER_NESTED_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer tab nested tracking checks' "$AER_NESTED_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-drag-nested-tracking-checks' "$AER_NESTED_APP/Contents/Info.plist"
    AER_NESTED_SOURCES=()
    while IFS= read -r AER_NESTED_SOURCE; do AER_NESTED_SOURCES+=("$AER_NESTED_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/tab-nested-tracking-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_NESTED_SOURCES[@]}" Tests/TabDragNestedTrackingTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_NESTED_BINARY"
fi
if [[ "$AER_NESTED_MODE" != --compile-only ]]; then
    if [[ ! -x "$AER_NESTED_BINARY" ]]; then echo "FAIL: Compile nested tracking checks before --run-only" >&2; exit 1; fi
    if [[ ${#AER_NESTED_ARGS[@]} -gt 0 ]]; then
        "$AER_NESTED_BINARY" "${AER_NESTED_ARGS[@]}"
    else
        "$AER_NESTED_BINARY"
    fi
fi

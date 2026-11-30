#!/bin/bash
set -euo pipefail
# Native execution must be launched through exec_command with
# sandbox_permissions=require_escalated; coordinate GUI fixtures serially.
AER_PROBE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_PROBE_ROOT"
AER_PROBE_MODE=""
AER_PROBE_ARGS=()
for AER_PROBE_ARGUMENT in "$@"; do
    case "$AER_PROBE_ARGUMENT" in
        --compile-only|--run-only)
            if [[ -n "$AER_PROBE_MODE" ]]; then
                echo "Choose one of --compile-only or --run-only" >&2
                exit 2
            fi
            AER_PROBE_MODE="$AER_PROBE_ARGUMENT"
            ;;
        --split|--private) AER_PROBE_ARGS+=("$AER_PROBE_ARGUMENT") ;;
        *) echo "Usage: $0 [--compile-only|--run-only] [--split] [--private]" >&2; exit 2 ;;
    esac
done
AER_PROBE_APP="$AER_PROBE_ROOT/.build/tests/TabDragManualProbe.app"
AER_PROBE_BINARY="$AER_PROBE_APP/Contents/MacOS/tab-drag-probe"
if [[ "$AER_PROBE_MODE" != --run-only ]]; then
    mkdir -p "$AER_PROBE_APP/Contents/MacOS" .build/tab-drag-probe-module-cache
    cp Resources/Info.plist "$AER_PROBE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_PROBE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-drag-probe' "$AER_PROBE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer drag probe' "$AER_PROBE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer drag probe' "$AER_PROBE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-drag-probe' "$AER_PROBE_APP/Contents/Info.plist"
    AER_PROBE_SOURCES=()
    while IFS= read -r AER_PROBE_SOURCE; do AER_PROBE_SOURCES+=("$AER_PROBE_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/tab-drag-probe-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_PROBE_SOURCES[@]}" Tests/TabDragManualProbe.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_PROBE_BINARY"
fi
if [[ "$AER_PROBE_MODE" != --compile-only ]]; then
    if [[ ! -x "$AER_PROBE_BINARY" ]]; then
        echo "FAIL: Compile the tab drag probe before using --run-only" >&2
        exit 1
    fi
    if [[ ${#AER_PROBE_ARGS[@]} -gt 0 ]]; then
        "$AER_PROBE_BINARY" "${AER_PROBE_ARGS[@]}"
    else
        "$AER_PROBE_BINARY"
    fi
fi

#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_DRAG_MODE="${1:-}"
case "$AER_DRAG_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_DRAG_STATE_APP="$AER_ROOT/.build/tests/TabDragTests.app"
AER_DRAG_ROOT_APP="$AER_ROOT/.build/tests/SplitDragIntegrationTests.app"
AER_DRAG_STATE_BINARY="$AER_DRAG_STATE_APP/Contents/MacOS/tab-drag-checks"
AER_DRAG_ROOT_BINARY="$AER_DRAG_ROOT_APP/Contents/MacOS/split-drag-checks"
if [[ "$AER_DRAG_MODE" != --run-only ]]; then
    source "$AER_ROOT/scripts/toolchain.sh"
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p .build/tests .build/tab-drag-module-cache
    AER_DRAG_SOURCES=()
    while IFS= read -r AER_DRAG_SOURCE; do
        AER_DRAG_SOURCES+=("$AER_DRAG_SOURCE")
    done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    compile_drag_fixture() {
        local fixture_app="$1" fixture_binary="$2" fixture_id="$3" fixture_name="$4" fixture_test="$5"
        mkdir -p "$fixture_app/Contents/MacOS"
        cp Resources/Info.plist "$fixture_app/Contents/Info.plist"
        /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$fixture_app/Contents/Info.plist"
        /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $fixture_id" "$fixture_app/Contents/Info.plist"
        /usr/libexec/PlistBuddy -c "Set :CFBundleName $fixture_name" "$fixture_app/Contents/Info.plist"
        /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $fixture_name" "$fixture_app/Contents/Info.plist"
        /usr/libexec/PlistBuddy -c "Set :CFBundleExecutable $(basename "$fixture_binary")" "$fixture_app/Contents/Info.plist"
        xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
            -module-cache-path .build/tab-drag-module-cache -target "$(uname -m)-apple-macos14.0" \
            -import-objc-header core/include/aer_core.h \
            Tests/TestSupport.swift "${AER_DRAG_SOURCES[@]}" "$fixture_test" \
            -L core/target/release -laer_core -lsqlite3 -liconv \
            -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$fixture_binary"
    }
    compile_drag_fixture "$AER_DRAG_STATE_APP" "$AER_DRAG_STATE_BINARY" dev.aer.tab-drag-tests \
        'aer tab drag checks' Tests/TabDragTests.swift
    compile_drag_fixture "$AER_DRAG_ROOT_APP" "$AER_DRAG_ROOT_BINARY" dev.aer.split-drag-tests \
        'aer split drag checks' Tests/SplitDragIntegrationTests.swift
fi
if [[ "$AER_DRAG_MODE" != --compile-only ]]; then
    for AER_DRAG_BINARY in "$AER_DRAG_STATE_BINARY" "$AER_DRAG_ROOT_BINARY"; do
        if [[ ! -x "$AER_DRAG_BINARY" ]]; then
            echo "Missing tab drag executable; run $0 --compile-only first" >&2
            exit 1
        fi
    done
    # The caller freezes Sources/ during compilation and invokes native fixtures
    # outside the shell sandbox, serially and separately from real app interaction.
    "$AER_DRAG_STATE_BINARY"
    "$AER_DRAG_ROOT_BINARY"
    "$AER_DRAG_ROOT_BINARY" --without-animation
fi

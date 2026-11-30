#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_OVERFLOW_MODE="${1:-}"
case "$AER_OVERFLOW_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_OVERFLOW_APP="$AER_ROOT/.build/tests/UnifiedTabRowTests.app"
AER_OVERFLOW_BINARY="$AER_OVERFLOW_APP/Contents/MacOS/unified-tab-row-checks"
if [[ "$AER_OVERFLOW_MODE" != --run-only ]]; then
    source "$AER_ROOT/scripts/toolchain.sh"
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p "$AER_OVERFLOW_APP/Contents/MacOS" .build/unified-tab-row-module-cache
    cp Resources/Info.plist "$AER_OVERFLOW_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_OVERFLOW_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.unified-tab-row-tests' "$AER_OVERFLOW_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer tab overflow checks' "$AER_OVERFLOW_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer tab overflow checks' "$AER_OVERFLOW_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable unified-tab-row-checks' "$AER_OVERFLOW_APP/Contents/Info.plist"
    AER_OVERFLOW_SOURCES=()
    while IFS= read -r AER_OVERFLOW_SOURCE; do
        AER_OVERFLOW_SOURCES+=("$AER_OVERFLOW_SOURCE")
    done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/unified-tab-row-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_OVERFLOW_SOURCES[@]}" Tests/UnifiedTabRowTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_OVERFLOW_BINARY"
fi
if [[ "$AER_OVERFLOW_MODE" != --compile-only ]]; then
    if [[ ! -x "$AER_OVERFLOW_BINARY" ]]; then
        echo "Missing tab overflow executable; run $0 --compile-only first" >&2
        exit 1
    fi
    # Native AppKit fixtures must be invoked outside the shell sandbox and run
    # serially; the caller coordinates the Sources/ freeze during compilation.
    "$AER_OVERFLOW_BINARY"
fi

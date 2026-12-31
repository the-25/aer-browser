#!/bin/bash
set -euo pipefail
# Native fixtures run serially through exec_command with require_escalated.
# The caller coordinates a Sources/ freeze throughout compilation.
AER_SEARCH_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_SEARCH_ROOT"
AER_SEARCH_MODE="${1:-}"
case "$AER_SEARCH_MODE" in
    ''|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_SEARCH_APP="$AER_SEARCH_ROOT/.build/tests/SearchLoadingTests.app"
AER_SEARCH_BINARY="$AER_SEARCH_APP/Contents/MacOS/search-loading-checks"
if [[ "$AER_SEARCH_MODE" != --run-only ]]; then
    mkdir -p "$AER_SEARCH_APP/Contents/MacOS" .build/search-loading-module-cache
    cp Resources/Info.plist "$AER_SEARCH_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_SEARCH_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.search-loading-tests' "$AER_SEARCH_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer Search loading checks' "$AER_SEARCH_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable search-loading-checks' "$AER_SEARCH_APP/Contents/Info.plist"
    AER_SEARCH_SOURCES=()
    while IFS= read -r AER_SEARCH_SOURCE; do AER_SEARCH_SOURCES+=("$AER_SEARCH_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING -D AER_MUSIC_TESTING \
        -module-cache-path .build/search-loading-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_SEARCH_SOURCES[@]}" Tests/SearchLoadingTests.swift Tests/MusicServiceTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_SEARCH_BINARY"
fi
if [[ "$AER_SEARCH_MODE" == --compile-only ]]; then exit 0; fi
if [[ ! -x "$AER_SEARCH_BINARY" ]]; then echo 'FAIL: Compile Search loading checks before --run-only' >&2; exit 1; fi
AER_SEARCH_PORT_FILE="$(mktemp "$AER_SEARCH_ROOT/.build/tests/search-loading-port.XXXXXX")"
python3 Tests/navigation_server.py "$AER_SEARCH_PORT_FILE" > .build/tests/search-loading-server.log 2>&1 &
AER_SEARCH_SERVER_PID=$!
cleanup_search_loading() {
    kill "$AER_SEARCH_SERVER_PID" 2>/dev/null || true
    wait "$AER_SEARCH_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_SEARCH_PORT_FILE"
}
trap cleanup_search_loading EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [[ -s "$AER_SEARCH_PORT_FILE" ]]; then break; fi
    if ! kill -0 "$AER_SEARCH_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
if [[ ! -s "$AER_SEARCH_PORT_FILE" ]]; then echo 'FAIL: Search loading loopback fixture failed to start' >&2; exit 1; fi
"$AER_SEARCH_BINARY" "$(cat "$AER_SEARCH_PORT_FILE")"

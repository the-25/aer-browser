#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_CLOSING_MODE="${1:-}"
case "$AER_CLOSING_MODE" in ''|--compile-only|--run-only) ;; *) exit 2 ;; esac
AER_CLOSING_BINARY="$AER_ROOT/.build/tests/scroll-closing-tests"
if [[ "$AER_CLOSING_MODE" != --run-only ]]; then
    mkdir -p .build/tests .build/scroll-closing-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING \
        -module-cache-path .build/scroll-closing-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/ScrollClosingTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_CLOSING_BINARY"
fi
if [[ "$AER_CLOSING_MODE" == --compile-only ]]; then exit 0; fi
AER_CLOSING_FOLDER="$(mktemp -d "$AER_ROOT/.build/tests/scroll-closing.XXXXXX")"
AER_CLOSING_PORT="$AER_CLOSING_FOLDER/port"
python3 Tests/scroll_position_server.py "$AER_CLOSING_PORT" > "$AER_CLOSING_FOLDER/server.log" 2>&1 &
AER_CLOSING_SERVER_PID=$!
cleanup_closing() {
    kill "$AER_CLOSING_SERVER_PID" 2>/dev/null || true
    wait "$AER_CLOSING_SERVER_PID" 2>/dev/null || true
    rm -rf "$AER_CLOSING_FOLDER"
}
trap cleanup_closing EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do [[ -s "$AER_CLOSING_PORT" ]] && break; sleep 0.1; done
[[ -s "$AER_CLOSING_PORT" ]] || { echo 'Scroll closing fixture server failed' >&2; exit 1; }
for AER_CLOSING_PHASE in close quit; do
    "$AER_CLOSING_BINARY" "$(cat "$AER_CLOSING_PORT")" "$AER_CLOSING_PHASE" \
        "$AER_CLOSING_FOLDER/$AER_CLOSING_PHASE.sqlite3" "$AER_CLOSING_FOLDER/$AER_CLOSING_PHASE.verified"
    [[ -f "$AER_CLOSING_FOLDER/$AER_CLOSING_PHASE.verified" ]] || {
        echo "Scroll $AER_CLOSING_PHASE fixture exited without verifying native termination" >&2
        exit 1
    }
done

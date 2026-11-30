#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_SCROLL_MODE="${1:-}"
case "$AER_SCROLL_MODE" in ''|--compile-only|--run-only) ;; *) exit 2 ;; esac
AER_SCROLL_BINARY="$AER_ROOT/.build/tests/scroll-session-tests"
if [[ "$AER_SCROLL_MODE" != --run-only ]]; then
    mkdir -p .build/tests .build/scroll-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING \
        -module-cache-path .build/scroll-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/ScrollSessionTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_SCROLL_BINARY"
fi
if [[ "$AER_SCROLL_MODE" == --compile-only ]]; then exit 0; fi
AER_SCROLL_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/scroll-port.XXXXXX")"
python3 Tests/scroll_position_server.py "$AER_SCROLL_PORT_FILE" > .build/tests/scroll-server.log 2>&1 &
AER_SCROLL_SERVER_PID=$!
cleanup_scroll() {
    kill "$AER_SCROLL_SERVER_PID" 2>/dev/null || true
    wait "$AER_SCROLL_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_SCROLL_PORT_FILE"
}
trap cleanup_scroll EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do [[ -s "$AER_SCROLL_PORT_FILE" ]] && break; sleep 0.1; done
[[ -s "$AER_SCROLL_PORT_FILE" ]] || { echo 'Scroll fixture server failed' >&2; exit 1; }
"$AER_SCROLL_BINARY" "$(cat "$AER_SCROLL_PORT_FILE")"

#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_TOOLS_MODE="${1:-}"
case "$AER_TOOLS_MODE" in
    ''|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_TOOLS_APP="$AER_ROOT/.build/tests/PageToolsIntegrationTests.app"
if [[ "$AER_TOOLS_MODE" != --run-only ]]; then
    source "$AER_ROOT/scripts/toolchain.sh"
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p "$AER_TOOLS_APP/Contents/MacOS" .build/page-tools-module-cache
    cp Resources/Info.plist "$AER_TOOLS_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_TOOLS_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.page-tools-integration-tests' "$AER_TOOLS_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable page-tools-checks' "$AER_TOOLS_APP/Contents/Info.plist"
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING \
        -module-cache-path .build/page-tools-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/PageToolsIntegrationTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -framework PDFKit \
        -o "$AER_TOOLS_APP/Contents/MacOS/page-tools-checks"
fi
if [[ "$AER_TOOLS_MODE" == --compile-only ]]; then exit 0; fi
AER_TOOLS_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/page-tools-port.XXXXXX")"
python3 Tests/page_tools_server.py "$AER_TOOLS_PORT_FILE" > .build/tests/page-tools-server.log 2>&1 &
AER_TOOLS_SERVER_PID=$!
cleanup_page_tools() {
    kill "$AER_TOOLS_SERVER_PID" 2>/dev/null || true
    wait "$AER_TOOLS_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_TOOLS_PORT_FILE"
}
trap cleanup_page_tools EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [[ -s "$AER_TOOLS_PORT_FILE" ]]; then break; fi
    sleep 0.1
done
[[ -s "$AER_TOOLS_PORT_FILE" ]] || { echo 'Page tools server failed to start' >&2; exit 1; }
"$AER_TOOLS_APP/Contents/MacOS/page-tools-checks" "$(cat "$AER_TOOLS_PORT_FILE")" "${2:-}"

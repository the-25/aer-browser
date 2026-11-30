#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_SHORTCUT_APP="$AER_ROOT/.build/tests/TabShortcutsTests.app"
AER_SHORTCUT_MODE="${1:-}"
case "$AER_SHORTCUT_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
if [[ "$AER_SHORTCUT_MODE" != --run-only ]]; then
mkdir -p "$AER_SHORTCUT_APP/Contents/MacOS" .build/module-cache
cp Resources/Info.plist "$AER_SHORTCUT_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_SHORTCUT_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-shortcut-tests' "$AER_SHORTCUT_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-shortcut-checks' "$AER_SHORTCUT_APP/Contents/Info.plist"
AER_SHORTCUT_SOURCES=()
while IFS= read -r AER_SHORTCUT_SOURCE; do AER_SHORTCUT_SOURCES+=("$AER_SHORTCUT_SOURCE"); done < <(rg --files Sources -g '*.swift' | sort)
xcrun swiftc -swift-version 5 -D AER_EXTERNAL_LINK_TESTING -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift "${AER_SHORTCUT_SOURCES[@]}" Tests/TabShortcutTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security \
    -o "$AER_SHORTCUT_APP/Contents/MacOS/tab-shortcut-checks"
fi
if [[ "$AER_SHORTCUT_MODE" == --compile-only ]]; then exit 0; fi
AER_SHORTCUT_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/tab-shortcut-port.XXXXXX")"
python3 Tests/navigation_server.py "$AER_SHORTCUT_PORT_FILE" > .build/tests/tab-shortcut-server.log 2>&1 &
AER_SHORTCUT_SERVER_PID=$!
cleanup_shortcut_fixture() {
    kill "$AER_SHORTCUT_SERVER_PID" 2>/dev/null || true
    wait "$AER_SHORTCUT_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_SHORTCUT_PORT_FILE"
}
trap cleanup_shortcut_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [[ -s "$AER_SHORTCUT_PORT_FILE" ]]; then break; fi
    sleep 0.1
done
[[ -s "$AER_SHORTCUT_PORT_FILE" ]] || { echo 'Shortcut loopback fixture did not start' >&2; exit 1; }
"$AER_SHORTCUT_APP/Contents/MacOS/tab-shortcut-checks" "$(cat "$AER_SHORTCUT_PORT_FILE")"

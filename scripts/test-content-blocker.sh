#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_BLOCKER_APP="$AER_ROOT/.build/tests/ContentBlockerTests.app"
mkdir -p "$AER_BLOCKER_APP/Contents/MacOS" .build/content-blocker-module-cache
cp Resources/Info.plist "$AER_BLOCKER_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_BLOCKER_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.content-blocker-tests' "$AER_BLOCKER_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer content blocker checks' "$AER_BLOCKER_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer content blocker checks' "$AER_BLOCKER_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable content-blocker-checks' "$AER_BLOCKER_APP/Contents/Info.plist"
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/content-blocker-module-cache \
    -target "$(uname -m)-apple-macos14.0" \
    Tests/TestSupport.swift Sources/ContentBlocker.swift Tests/ContentBlockerTests.swift \
    -framework AppKit -framework WebKit -o "$AER_BLOCKER_APP/Contents/MacOS/content-blocker-checks"
AER_BLOCKER_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/content-blocker-port.XXXXXX")"
python3 Tests/content_blocker_server.py "$AER_BLOCKER_PORT_FILE" > .build/tests/content-blocker-server.log 2>&1 &
AER_BLOCKER_SERVER_PID=$!
cleanup_content_blocker_fixture() {
    kill "$AER_BLOCKER_SERVER_PID" 2>/dev/null || true
    wait "$AER_BLOCKER_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_BLOCKER_PORT_FILE"
}
trap cleanup_content_blocker_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_BLOCKER_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_BLOCKER_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
if [ ! -s "$AER_BLOCKER_PORT_FILE" ]; then
    printf '%s\n' 'Content blocker loopback fixture did not start. See .build/tests/content-blocker-server.log.' >&2
    exit 1
fi
"$AER_BLOCKER_APP/Contents/MacOS/content-blocker-checks" "$(cat "$AER_BLOCKER_PORT_FILE")"

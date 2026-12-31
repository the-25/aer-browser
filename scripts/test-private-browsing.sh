#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
source scripts/test-swift-sources.sh
AER_PRIVATE_APP="$AER_ROOT/.build/tests/PrivateBrowsingTests.app"
mkdir -p "$AER_PRIVATE_APP/Contents/MacOS" .build/private-module-cache
cp Resources/Info.plist "$AER_PRIVATE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_PRIVATE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.private-browsing-tests' "$AER_PRIVATE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer private browsing checks' "$AER_PRIVATE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer private browsing checks' "$AER_PRIVATE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable private-browsing-checks' "$AER_PRIVATE_APP/Contents/Info.plist"
compile_aer_app_test .build/private-module-cache Tests/PrivateBrowsingTests.swift \
    -o "$AER_PRIVATE_APP/Contents/MacOS/private-browsing-checks"
AER_PRIVATE_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/private-port.XXXXXX")"
python3 Tests/navigation_server.py "$AER_PRIVATE_PORT_FILE" > .build/tests/private-browsing-server.log 2>&1 &
AER_PRIVATE_SERVER_PID=$!
cleanup_private_fixture() {
    kill "$AER_PRIVATE_SERVER_PID" 2>/dev/null || true
    wait "$AER_PRIVATE_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_PRIVATE_PORT_FILE"
}
trap cleanup_private_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_PRIVATE_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_PRIVATE_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
test -s "$AER_PRIVATE_PORT_FILE"
"$AER_PRIVATE_APP/Contents/MacOS/private-browsing-checks" "$(cat "$AER_PRIVATE_PORT_FILE")"

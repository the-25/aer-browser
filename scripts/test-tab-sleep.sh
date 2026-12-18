#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
source scripts/test-swift-sources.sh
mkdir -p .build/tests/TabSleepTests.app/Contents/MacOS .build/module-cache
AER_ZOOM_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/tab-sleep-port.XXXXXX")"
python3 Tests/navigation_server.py "$AER_ZOOM_PORT_FILE" > .build/tests/tab-sleep-server.log 2>&1 &
AER_ZOOM_SERVER_PID=$!
cleanup_tab-sleep_fixture() {
    kill "$AER_ZOOM_SERVER_PID" 2>/dev/null || true
    wait "$AER_ZOOM_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_ZOOM_PORT_FILE"
}
trap cleanup_tab-sleep_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_ZOOM_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_ZOOM_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
test -s "$AER_ZOOM_PORT_FILE"
cp Resources/Info.plist .build/tests/TabSleepTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' .build/tests/TabSleepTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-sleep-tests' .build/tests/TabSleepTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer tab-sleep checks' .build/tests/TabSleepTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer tab-sleep checks' .build/tests/TabSleepTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-sleep-checks' .build/tests/TabSleepTests.app/Contents/Info.plist
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift Sources/AerLocalization.swift "${AER_BROWSER_MODEL_SOURCES[@]}" \
    Sources/SplitLayout.swift Tests/TabSleepTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o .build/tests/TabSleepTests.app/Contents/MacOS/tab-sleep-checks
.build/tests/TabSleepTests.app/Contents/MacOS/tab-sleep-checks "$(cat "$AER_ZOOM_PORT_FILE")"

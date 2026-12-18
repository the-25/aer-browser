#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
source scripts/test-swift-sources.sh
mkdir -p .build/tests
AER_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/port.XXXXXX")"
python3 Tests/navigation_server.py "$AER_PORT_FILE" > .build/tests/server.log 2>&1 &
AER_SERVER_PID=$!
cleanup_navigation_fixture() {
    kill "$AER_SERVER_PID" 2>/dev/null || true
    wait "$AER_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_PORT_FILE"
}
trap cleanup_navigation_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
if [ ! -s "$AER_PORT_FILE" ]; then
    printf '%s\n' 'Navigation fixture did not start. See .build/tests/server.log.' >&2
    exit 1
fi
mkdir -p .build/tests/NavigationTests.app/Contents/MacOS
cp Resources/Info.plist .build/tests/NavigationTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' .build/tests/NavigationTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.navigation-tests' .build/tests/NavigationTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer navigation checks' .build/tests/NavigationTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer navigation checks' .build/tests/NavigationTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable navigation-checks' .build/tests/NavigationTests.app/Contents/Info.plist
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Sources/AerLocalization.swift "${AER_BROWSER_MODEL_SOURCES[@]}" \
    Sources/SplitLayout.swift Tests/WebNavigationTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o .build/tests/NavigationTests.app/Contents/MacOS/navigation-checks
.build/tests/NavigationTests.app/Contents/MacOS/navigation-checks "$(cat "$AER_PORT_FILE")"

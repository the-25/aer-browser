#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
mkdir -p .build/tests/PrivateWindowTests.app/Contents/MacOS .build/module-cache
AER_PRIVATE_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/private-window-port.XXXXXX")"
python3 Tests/navigation_server.py "$AER_PRIVATE_PORT_FILE" > .build/tests/private-window-server.log 2>&1 &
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
    sleep 0.1
done
test -s "$AER_PRIVATE_PORT_FILE"
cp Resources/Info.plist .build/tests/PrivateWindowTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' .build/tests/PrivateWindowTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.private-window-tests' .build/tests/PrivateWindowTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable private-window-checks' .build/tests/PrivateWindowTests.app/Contents/Info.plist
AER_PRIVATE_SOURCES=()
while IFS= read -r AER_PRIVATE_SOURCE; do AER_PRIVATE_SOURCES+=("$AER_PRIVATE_SOURCE"); done < <(rg --files Sources -g '*.swift' | sort)
xcrun swiftc -swift-version 5 -D AER_EXTERNAL_LINK_TESTING -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift "${AER_PRIVATE_SOURCES[@]}" Tests/PrivateWindowTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security \
    -o .build/tests/PrivateWindowTests.app/Contents/MacOS/private-window-checks
.build/tests/PrivateWindowTests.app/Contents/MacOS/private-window-checks "$(cat "$AER_PRIVATE_PORT_FILE")"

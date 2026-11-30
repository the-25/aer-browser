#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_ICON_APP="$AER_ROOT/.build/tests/SiteIconPersistenceTests.app"
mkdir -p "$AER_ICON_APP/Contents/MacOS" .build/module-cache
AER_ICON_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/site-icon-port.XXXXXX")"
python3 Tests/site_icon_persistence_server.py "$AER_ICON_PORT_FILE" > .build/tests/site-icon-server.log 2>&1 &
AER_ICON_SERVER_PID=$!
cleanup_icon_fixture() {
    kill "$AER_ICON_SERVER_PID" 2>/dev/null || true
    wait "$AER_ICON_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_ICON_PORT_FILE"
}
trap cleanup_icon_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_ICON_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_ICON_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
if [ ! -s "$AER_ICON_PORT_FILE" ]; then
    printf '%s\n' 'Icon persistence fixture did not start. See .build/tests/site-icon-server.log.' >&2
    exit 1
fi
cp Resources/Info.plist "$AER_ICON_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_ICON_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.site-icon-persistence-tests' "$AER_ICON_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable site-icon-persistence-checks' "$AER_ICON_APP/Contents/Info.plist"
AER_ICON_SOURCES=()
while IFS= read -r AER_ICON_SOURCE; do AER_ICON_SOURCES+=("$AER_ICON_SOURCE"); done < <(rg --files Sources -g '*.swift' | sort)
xcrun swiftc -swift-version 5 -D AER_EXTERNAL_LINK_TESTING -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift "${AER_ICON_SOURCES[@]}" Tests/SiteIconPersistenceTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security \
    -o "$AER_ICON_APP/Contents/MacOS/site-icon-persistence-checks"
"$AER_ICON_APP/Contents/MacOS/site-icon-persistence-checks" "$(cat "$AER_ICON_PORT_FILE")"

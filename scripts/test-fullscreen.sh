#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_FULLSCREEN_APP="$AER_ROOT/.build/tests/FullscreenTests.app"
mkdir -p "$AER_FULLSCREEN_APP/Contents/MacOS" .build/fullscreen-module-cache
cp Resources/Info.plist "$AER_FULLSCREEN_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_FULLSCREEN_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.fullscreen-tests' "$AER_FULLSCREEN_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer fullscreen checks' "$AER_FULLSCREEN_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer fullscreen checks' "$AER_FULLSCREEN_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable fullscreen-checks' "$AER_FULLSCREEN_APP/Contents/Info.plist"
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/fullscreen-module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift Sources/AerLocalization.swift Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift \
    Sources/SplitLayout.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/FullscreenTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework WebKit -framework Security -o "$AER_FULLSCREEN_APP/Contents/MacOS/fullscreen-checks"
AER_FULLSCREEN_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/fullscreen-port.XXXXXX")"
python3 Tests/fullscreen_server.py "$AER_FULLSCREEN_PORT_FILE" > .build/tests/fullscreen-server.log 2>&1 &
AER_FULLSCREEN_SERVER_PID=$!
cleanup_fullscreen_fixture() {
    kill "$AER_FULLSCREEN_SERVER_PID" 2>/dev/null || true
    wait "$AER_FULLSCREEN_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_FULLSCREEN_PORT_FILE"
}
trap cleanup_fullscreen_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_FULLSCREEN_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_FULLSCREEN_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
test -s "$AER_FULLSCREEN_PORT_FILE"
"$AER_FULLSCREEN_APP/Contents/MacOS/fullscreen-checks" "$(cat "$AER_FULLSCREEN_PORT_FILE")"

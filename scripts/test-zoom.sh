#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
mkdir -p .build/tests/PageZoomTests.app/Contents/MacOS .build/module-cache
AER_ZOOM_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/zoom-port.XXXXXX")"
python3 Tests/navigation_server.py "$AER_ZOOM_PORT_FILE" > .build/tests/zoom-server.log 2>&1 &
AER_ZOOM_SERVER_PID=$!
cleanup_zoom_fixture() {
    kill "$AER_ZOOM_SERVER_PID" 2>/dev/null || true
    wait "$AER_ZOOM_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_ZOOM_PORT_FILE"
}
trap cleanup_zoom_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_ZOOM_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_ZOOM_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
test -s "$AER_ZOOM_PORT_FILE"
cp Resources/Info.plist .build/tests/PageZoomTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' .build/tests/PageZoomTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.zoom-tests' .build/tests/PageZoomTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer zoom checks' .build/tests/PageZoomTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer zoom checks' .build/tests/PageZoomTests.app/Contents/Info.plist
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable zoom-checks' .build/tests/PageZoomTests.app/Contents/Info.plist
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift Sources/AerLocalization.swift Sources/HomeBackground.swift Sources/Theme.swift Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift \
    Sources/SplitLayout.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/PageZoomTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o .build/tests/PageZoomTests.app/Contents/MacOS/zoom-checks
.build/tests/PageZoomTests.app/Contents/MacOS/zoom-checks "$(cat "$AER_ZOOM_PORT_FILE")"

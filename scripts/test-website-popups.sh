#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_WEBSITE_POPUP_APP="$AER_ROOT/.build/tests/WebsitePopupTests.app"
mkdir -p "$AER_WEBSITE_POPUP_APP/Contents/MacOS" .build/website-popup-module-cache
cp Resources/Info.plist "$AER_WEBSITE_POPUP_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_WEBSITE_POPUP_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.website-popup-tests' "$AER_WEBSITE_POPUP_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer website popup checks' "$AER_WEBSITE_POPUP_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer website popup checks' "$AER_WEBSITE_POPUP_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable website-popup-checks' "$AER_WEBSITE_POPUP_APP/Contents/Info.plist"
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/website-popup-module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift Sources/AerLocalization.swift Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift \
    Sources/SplitLayout.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/WebsitePopupTests.swift \
    Sources/HomeBackground.swift Sources/Theme.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_WEBSITE_POPUP_APP/Contents/MacOS/website-popup-checks"
AER_WEBSITE_POPUP_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/website-popup-port.XXXXXX")"
python3 Tests/website_popup_server.py "$AER_WEBSITE_POPUP_PORT_FILE" > .build/tests/website-popup-server.log 2>&1 &
AER_WEBSITE_POPUP_SERVER_PID=$!
cleanup_website_popup_fixture() {
    kill "$AER_WEBSITE_POPUP_SERVER_PID" 2>/dev/null || true
    wait "$AER_WEBSITE_POPUP_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_WEBSITE_POPUP_PORT_FILE"
}
trap cleanup_website_popup_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_WEBSITE_POPUP_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_WEBSITE_POPUP_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
if [ ! -s "$AER_WEBSITE_POPUP_PORT_FILE" ]; then
    printf '%s\n' 'Website popup loopback fixture did not start. See .build/tests/website-popup-server.log.' >&2
    exit 1
fi
read -r AER_WEBSITE_APP_PORT AER_WEBSITE_PROVIDER_PORT < "$AER_WEBSITE_POPUP_PORT_FILE"
"$AER_WEBSITE_POPUP_APP/Contents/MacOS/website-popup-checks" "$AER_WEBSITE_APP_PORT" "$AER_WEBSITE_PROVIDER_PORT" "$@"

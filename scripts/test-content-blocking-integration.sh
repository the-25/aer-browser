#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_BLOCKER_APP="$AER_ROOT/.build/tests/ContentBlockingIntegrationTests.app"
mkdir -p "$AER_BLOCKER_APP/Contents/MacOS" .build/content-blocker-module-cache
cp Resources/Info.plist "$AER_BLOCKER_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_BLOCKER_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.content-blocking-integration-tests' "$AER_BLOCKER_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer content blocking integration checks' "$AER_BLOCKER_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer content blocking integration checks' "$AER_BLOCKER_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable content-blocking-integration-checks' "$AER_BLOCKER_APP/Contents/Info.plist"
source "$AER_ROOT/scripts/toolchain.sh"
"$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
AER_BLOCKING_SOURCES=(Sources/AerLocalization.swift Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift
    Sources/AddressResolver.swift Sources/SplitLayout.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift
    Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift)
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/content-blocker-module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift "${AER_BLOCKING_SOURCES[@]}" Tests/ContentBlockingIntegrationTests.swift Tests/ContentBlockingRelatedTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_BLOCKER_APP/Contents/MacOS/content-blocking-integration-checks"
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
"$AER_BLOCKER_APP/Contents/MacOS/content-blocking-integration-checks" "$(cat "$AER_BLOCKER_PORT_FILE")"

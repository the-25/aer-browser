#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_IMPORT_MODE="${1:-}"
AER_IMPORT_APP="$AER_ROOT/.build/tests/ImportAccessTests.app"
case "$AER_IMPORT_MODE" in
    ""|--compile-only|--run-only|--manual-grant) ;;
    *) echo "Usage: $0 [--compile-only|--run-only|--manual-grant]" >&2; exit 2 ;;
esac
if [[ "$AER_IMPORT_MODE" != --run-only && "$AER_IMPORT_MODE" != --manual-grant ]]; then
    mkdir -p .build/tests .build/module-cache
    for AER_IMPORT_TEST in BrowserImportAccessTests BrowserImportSessionTests; do
    if [[ "$AER_IMPORT_TEST" == BrowserImportAccessTests ]]; then AER_IMPORT_BINARY=import-access-tests; else AER_IMPORT_BINARY=import-session-tests; fi
    xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache \
        -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift Sources/AerLocalization.swift Sources/BrowserImport.swift Sources/Models.swift \
        Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift \
        Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift \
        Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Sources/SplitLayout.swift Sources/Theme.swift Sources/HomeBackground.swift \
        Sources/BrowserImportSources.swift Sources/BrowserImportView.swift "Tests/$AER_IMPORT_TEST.swift" \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security \
        -o ".build/tests/$AER_IMPORT_BINARY"
    done
    mkdir -p "$AER_IMPORT_APP/Contents/MacOS"
    cp Resources/Info.plist "$AER_IMPORT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_IMPORT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.import-access-tests' "$AER_IMPORT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName ImportAccessTests' "$AER_IMPORT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName ImportAccessTests' "$AER_IMPORT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable import-access-checks' "$AER_IMPORT_APP/Contents/Info.plist"
    cp .build/tests/import-access-tests "$AER_IMPORT_APP/Contents/MacOS/import-access-checks"
fi
if [[ "$AER_IMPORT_MODE" == --compile-only ]]; then exit 0; fi
if [[ "$AER_IMPORT_MODE" == --manual-grant ]]; then
    "$AER_IMPORT_APP/Contents/MacOS/import-access-checks" panel-manual
    exit 0
fi
"$AER_IMPORT_APP/Contents/MacOS/import-access-checks"
.build/tests/import-session-tests

#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_UNIVERSAL_IMPORT_MODE="${1:-}"
AER_UNIVERSAL_IMPORT_APP="$AER_ROOT/.build/tests/UniversalImportUIFixture.app"
case "$AER_UNIVERSAL_IMPORT_MODE" in
    ""|--compile-only|--run-only|--manual) ;;
    *) echo "Usage: $0 [--compile-only|--run-only|--manual]" >&2; exit 2 ;;
esac
if [[ "$AER_UNIVERSAL_IMPORT_MODE" != --run-only && "$AER_UNIVERSAL_IMPORT_MODE" != --manual ]]; then
    mkdir -p .build/tests .build/universal-import-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/universal-import-module-cache \
        -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift Sources/AerLocalization.swift Sources/BrowserImport.swift Sources/Models.swift \
        Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/Downloads.swift \
        Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift \
        Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift \
        Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Sources/SplitLayout.swift Sources/Theme.swift Sources/HomeBackground.swift \
        Sources/BrowserImportSources.swift Sources/BrowserImportView.swift Tests/UniversalImportUITests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security \
        -o .build/tests/universal-import-ui-tests
    mkdir -p "$AER_UNIVERSAL_IMPORT_APP/Contents/MacOS"
    cp Resources/Info.plist "$AER_UNIVERSAL_IMPORT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_UNIVERSAL_IMPORT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.universal-import-ui-tests' "$AER_UNIVERSAL_IMPORT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName UniversalImportUIFixture' "$AER_UNIVERSAL_IMPORT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName UniversalImportUIFixture' "$AER_UNIVERSAL_IMPORT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable universal-import-ui-tests' "$AER_UNIVERSAL_IMPORT_APP/Contents/Info.plist"
    cp .build/tests/universal-import-ui-tests "$AER_UNIVERSAL_IMPORT_APP/Contents/MacOS/universal-import-ui-tests"
fi
if [[ "$AER_UNIVERSAL_IMPORT_MODE" == --manual ]]; then
    "$AER_UNIVERSAL_IMPORT_APP/Contents/MacOS/universal-import-ui-tests" --manual
    exit 0
fi
if [[ "$AER_UNIVERSAL_IMPORT_MODE" != --compile-only ]]; then
    .build/tests/universal-import-ui-tests
fi

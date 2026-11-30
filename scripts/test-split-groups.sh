#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_GROUP_MODE="${1:-}"
case "$AER_GROUP_MODE" in
    ""|--compile-only|--run-only|--regressions) ;;
    *) echo "Usage: $0 [--compile-only|--run-only|--regressions]" >&2; exit 2 ;;
esac
if [[ "$AER_GROUP_MODE" == --regressions ]]; then
    mkdir -p .build/tests .build/module-cache
    for AER_GROUP_FIXTURE in SplitViewModelTests ClosedTabsTests TabCommandsTests SessionReliabilityTests; do
        AER_GROUP_REGRESSION_BINARY="$AER_ROOT/.build/tests/saved-group-$AER_GROUP_FIXTURE"
        xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache \
            -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
            Tests/TestSupport.swift Sources/AerLocalization.swift Sources/BrowserImport.swift Sources/Models.swift \
            Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift Sources/SplitLayout.swift \
            Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift \
            Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift "Tests/$AER_GROUP_FIXTURE.swift" \
            -L core/target/release -laer_core -lsqlite3 -liconv \
            -framework AppKit -framework WebKit -framework Security -o "$AER_GROUP_REGRESSION_BINARY"
        "$AER_GROUP_REGRESSION_BINARY"
    done
    exit 0
fi
AER_GROUP_APP="$AER_ROOT/.build/tests/SplitGroupsTests.app"
AER_GROUP_BINARY="$AER_GROUP_APP/Contents/MacOS/split-group-checks"
if [[ "$AER_GROUP_MODE" != --run-only ]]; then
    mkdir -p "$AER_GROUP_APP/Contents/MacOS" .build/module-cache
    cp Resources/Info.plist "$AER_GROUP_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_GROUP_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.split-group-tests' "$AER_GROUP_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer split group checks' "$AER_GROUP_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable split-group-checks' "$AER_GROUP_APP/Contents/Info.plist"
    AER_GROUP_SOURCES=()
    while IFS= read -r AER_GROUP_SOURCE; do AER_GROUP_SOURCES+=("$AER_GROUP_SOURCE"); done < <(rg --files Sources -g '*.swift' | LC_ALL=C sort)
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_GROUP_SOURCES[@]}" Tests/SplitGroupsTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_GROUP_BINARY"
fi
if [[ "$AER_GROUP_MODE" != --compile-only ]]; then "$AER_GROUP_BINARY"; fi

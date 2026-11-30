#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$AER_ROOT/scripts/toolchain.sh"
cd "$AER_ROOT"
"$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
mkdir -p .build/tests .build/module-cache
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift Sources/AerLocalization.swift Sources/Theme.swift Sources/HomeBackground.swift Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift \
    Sources/CoreStore.swift Sources/AddressResolver.swift Sources/SplitLayout.swift Sources/Downloads.swift Sources/DownloadRecovery.swift \
    Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/SessionReliabilityTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework WebKit -framework Security -o .build/tests/session-reliability-tests
.build/tests/session-reliability-tests

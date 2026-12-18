#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/tests .build/overview-module-cache
xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_TAB_OVERVIEW_TESTING -D AER_LAYOUT_TESTING \
    -module-cache-path .build/overview-module-cache -target "$(uname -m)-apple-macos14.0" \
    -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/TabOverviewTests.swift Tests/TabOverviewSplitPreviewTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o .build/tests/tab-overview-checks
.build/tests/tab-overview-checks
xcrun swiftc -swift-version 5 -parse-as-library -D AER_TAB_OVERVIEW_TESTING \
    -module-cache-path .build/overview-module-cache -target "$(uname -m)-apple-macos14.0" \
    Sources/KeyboardShortcuts.swift Sources/Theme.swift Sources/AerLocalization.swift \
    Tests/TabOverviewShortcutTests.swift -o .build/tests/tab-overview-shortcut-checks
.build/tests/tab-overview-shortcut-checks

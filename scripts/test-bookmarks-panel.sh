#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/tests .build/bookmarks-module-cache
xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING \
  -module-cache-path .build/bookmarks-module-cache -target "$(uname -m)-apple-macos14.0" \
  -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/BookmarksPanelTests.swift \
  -L core/target/release -laer_core -lsqlite3 -liconv \
  -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o .build/tests/bookmarks-panel-tests
.build/tests/bookmarks-panel-tests

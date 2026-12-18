#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/tests .build/spaces-module-cache
build="$(mktemp -d "$PWD/.build/tests/saved-tab-sets.XXXXXX")"
xcrun swiftc -swift-version 5 -whole-module-optimization -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_SAVED_TAB_SETS_TESTING \
    -module-cache-path .build/spaces-module-cache -target "$(uname -m)-apple-macos14.0" \
    -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/SavedTabSetTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$build/checks"
"$build/checks"

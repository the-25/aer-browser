#!/bin/bash
set -euo pipefail
AER_APPEARANCE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_APPEARANCE_ROOT"
mkdir -p .build/tests .build/appearance-module-cache
xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING \
    -module-cache-path .build/appearance-module-cache -target "$(uname -m)-apple-macos14.0" \
    -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/HomeAppearanceTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o .build/tests/home-appearance-checks
.build/tests/home-appearance-checks

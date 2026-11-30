#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
mkdir -p .build/tests .build/module-cache
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" \
    Tests/TestSupport.swift Sources/AerLocalization.swift Sources/Theme.swift Sources/AerIcon.swift \
    Sources/DefaultBrowser.swift Tests/DefaultBrowserTests.swift \
    -framework AppKit -framework SwiftUI -o .build/tests/default-browser-tests
.build/tests/default-browser-tests

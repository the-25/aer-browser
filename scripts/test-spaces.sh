#!/bin/bash
set -euo pipefail
AER_SPACES_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_SPACES_ROOT"
mkdir -p .build/tests .build/spaces-module-cache
xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING \
    -module-cache-path .build/spaces-module-cache -target "$(uname -m)-apple-macos14.0" \
    -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/HomeColorRenderTrace.swift Tests/SpacesTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -framework ScreenCaptureKit -o .build/tests/spaces-checks
.build/tests/spaces-checks "$@"

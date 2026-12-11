#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
mkdir -p .build/tests .build/module-cache
# Pure input stream: no application, window or event synthesis.
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" \
    Tests/TestSupport.swift Sources/TabOverviewPinch.swift Tests/TabOverviewPinchTests.swift \
    -framework AppKit -o .build/tests/tab-overview-tests
.build/tests/tab-overview-tests
# The "ruler": the grid on 8 points, equal gaps and margins.
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" \
    Tests/TestSupport.swift Sources/TabOverviewLayout.swift Tests/TabOverviewLayoutTests.swift \
    -framework AppKit -o .build/tests/tab-overview-layout-tests
.build/tests/tab-overview-layout-tests

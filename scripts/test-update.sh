#!/bin/bash
set -euo pipefail
AER_UPDATE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_UPDATE_ROOT"
mkdir -p .build/tests .build/update-module-cache
xcrun swiftc -swift-version 5 -parse-as-library \
    -module-cache-path .build/update-module-cache -target "$(uname -m)-apple-macos14.0" \
    Sources/UpdateCheck.swift Sources/AerLocalization.swift Tests/TestSupport.swift Tests/UpdateCheckTests.swift \
    -o .build/tests/update-checks
.build/tests/update-checks

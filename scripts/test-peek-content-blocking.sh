#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
source scripts/toolchain.sh
"$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
mkdir -p .build/tests .build/content-blocker-module-cache
binary=.build/tests/peek-content-blocking
xcrun swiftc -swift-version 5 -whole-module-optimization -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_RELEASE_FEATURES \
    -module-cache-path .build/content-blocker-module-cache -target "$(uname -m)-apple-macos14.0" \
    -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/PeekContentBlockingTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$binary"
python3 Tests/content_blocker_server.py --peek "$binary"

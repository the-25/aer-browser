#!/bin/bash
set -euo pipefail
AER_CHROME_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_CHROME_ROOT"
AER_CHROME_MODE="${1:-}"
case "$AER_CHROME_MODE" in ''|--compile-only|--run-only|--capture-only) ;; *) exit 2 ;; esac
AER_CHROME_BINARY="$AER_CHROME_ROOT/.build/tests/browser-chrome-checks"
if [[ "$AER_CHROME_MODE" != --run-only && "$AER_CHROME_MODE" != --capture-only ]]; then
    mkdir -p .build/tests .build/chrome-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING \
        -module-cache-path .build/chrome-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/BrowserChromeTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_CHROME_BINARY"
fi
if [[ "$AER_CHROME_MODE" == --compile-only ]]; then exit 0; fi
if [[ "$AER_CHROME_MODE" == --capture-only ]]; then "$AER_CHROME_BINARY" --capture-only
else "$AER_CHROME_BINARY"; fi

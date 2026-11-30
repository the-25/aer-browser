#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_BROAD_MODE="${1:-}"
case "$AER_BROAD_MODE" in
    ''|--compile-only|--run-only) ;;
    *) echo 'Expected --compile-only or --run-only' >&2; exit 2 ;;
esac
if [[ "$AER_BROAD_MODE" != --run-only ]]; then
    mkdir -p .build/tests .build/broad-import-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/broad-import-module-cache \
        -target "$(uname -m)-apple-macos14.0" Tests/TestSupport.swift Sources/BrowserImport.swift \
        Sources/BrowserImportSources.swift Tests/BroadBrowserImportTests.swift -lsqlite3 -o .build/tests/broad-import-tests
fi
if [[ "$AER_BROAD_MODE" != --compile-only ]]; then .build/tests/broad-import-tests; fi

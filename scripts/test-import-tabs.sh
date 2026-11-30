#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_TABS_MODE="${1:-}"
case "$AER_TABS_MODE" in
    ''|--compile-only|--run-only) ;;
    *) echo 'Expected --compile-only or --run-only' >&2; exit 2 ;;
esac
if [[ "$AER_TABS_MODE" != --run-only ]]; then
    mkdir -p .build/tests .build/import-tabs-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/import-tabs-module-cache \
        -target "$(uname -m)-apple-macos14.0" \
        Tests/TestSupport.swift Sources/BrowserImport.swift Sources/BrowserImportTabs.swift \
        Tests/BrowserImportTabsTests.swift -lsqlite3 -o .build/tests/import-tabs-tests
fi
if [[ "$AER_TABS_MODE" != --compile-only ]]; then .build/tests/import-tabs-tests; fi

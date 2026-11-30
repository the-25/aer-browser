#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_MIGRATION_MODE="${1:-}"
case "$AER_MIGRATION_MODE" in ''|--compile-only|--run-only) ;; *) exit 2 ;; esac
if [[ "$AER_MIGRATION_MODE" != --run-only ]]; then
    mkdir -p .build/tests .build/migration-apply-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING \
        -module-cache-path .build/migration-apply-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/BrowserMigrationApplyTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o .build/tests/migration-apply-tests
fi
if [[ "$AER_MIGRATION_MODE" != --compile-only ]]; then .build/tests/migration-apply-tests; fi

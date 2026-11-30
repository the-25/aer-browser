#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_PASSWORD_MODE="${1:-}"
case "$AER_PASSWORD_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
if [[ "$AER_PASSWORD_MODE" != --run-only ]]; then
    mkdir -p .build/tests .build/module-cache
    xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache \
        -target "$(uname -m)-apple-macos14.0" Tests/TestSupport.swift Sources/AerLocalization.swift \
        Sources/Models.swift Sources/DownloadHistory.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift \
        Sources/PasswordManager.swift Tests/PasswordManagerTests.swift \
        -framework AppKit -framework WebKit -framework Security -o .build/tests/password-manager-tests
fi
if [[ "$AER_PASSWORD_MODE" == --compile-only ]]; then exit 0; fi
.build/tests/password-manager-tests

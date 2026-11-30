#!/bin/bash
# Run native fixtures through exec_command with require_escalated, per AGENTS.md.
set -euo pipefail
AER_PASSWORD_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_PASSWORD_ROOT"
AER_PASSWORD_MODE="${1:-}"
case "$AER_PASSWORD_MODE" in
    ''|--compile-only|--run-only) ;;
    *) printf '%s\n' "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
if [[ $# -gt 1 ]]; then printf '%s\n' 'Unexpected arguments' >&2; exit 2; fi
if [[ "$AER_PASSWORD_MODE" != --run-only ]]; then
    mkdir -p .build/tests .build/password-store-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library \
        -module-cache-path "$AER_PASSWORD_ROOT/.build/password-store-module-cache" \
        -target "$(uname -m)-apple-macos14.0" \
        Tests/TestSupport.swift Sources/PasswordStore.swift Tests/PasswordStoreTests.swift \
        -framework Security -o .build/tests/password-store-tests
fi
if [[ "$AER_PASSWORD_MODE" == --compile-only ]]; then exit 0; fi
if [[ ! -x .build/tests/password-store-tests ]]; then
    printf '%s\n' 'Compile the password fixture before --run-only.' >&2
    exit 1
fi
.build/tests/password-store-tests

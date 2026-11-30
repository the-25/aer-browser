#!/bin/bash
# Run native fixtures through exec_command with require_escalated, per AGENTS.md.
set -euo pipefail
AER_SECRETS_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_SECRETS_ROOT"
AER_SECRETS_MODE="${1:-}"
case "$AER_SECRETS_MODE" in
    ''|--compile-only|--run-only) ;;
    *) printf '%s\n' "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
if [[ $# -gt 1 ]]; then printf '%s\n' 'Unexpected arguments' >&2; exit 2; fi
if [[ "$AER_SECRETS_MODE" != --run-only ]]; then
    mkdir -p .build/tests .build/import-secrets-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library \
        -module-cache-path "$AER_SECRETS_ROOT/.build/import-secrets-module-cache" \
        -target "$(uname -m)-apple-macos14.0" \
        Tests/TestSupport.swift Sources/BrowserImport.swift Sources/PasswordStore.swift \
        Sources/BrowserImportSecrets.swift Tests/BrowserImportSecretsTests.swift \
        -framework Security -lsqlite3 -o .build/tests/import-secrets-tests
fi
if [[ "$AER_SECRETS_MODE" == --compile-only ]]; then exit 0; fi
if [[ ! -x .build/tests/import-secrets-tests ]]; then
    printf '%s\n' 'Compile the import secret fixture before --run-only.' >&2
    exit 1
fi
.build/tests/import-secrets-tests

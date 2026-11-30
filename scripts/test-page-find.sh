#!/bin/bash
# Native execution requires exec_command require_escalated, per AGENTS.md.
set -euo pipefail
AER_FIND_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_FIND_ROOT"
AER_FIND_MODE="${1:-}"
case "$AER_FIND_MODE" in
    ''|--compile-only|--run-only) ;;
    *) printf '%s\n' "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
if [[ $# -gt 1 ]]; then printf '%s\n' 'Unexpected arguments' >&2; exit 2; fi
if [[ "$AER_FIND_MODE" != --run-only ]]; then
    mkdir -p .build/tests .build/page-find-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library \
        -module-cache-path "$AER_FIND_ROOT/.build/page-find-module-cache" \
        -target "$(uname -m)-apple-macos14.0" \
        Tests/TestSupport.swift Sources/AerLocalization.swift Sources/Theme.swift \
        Sources/PageFind.swift Sources/PageFindView.swift Tests/PageFindTests.swift \
        -framework AppKit -framework SwiftUI -framework WebKit -o .build/tests/page-find-tests
fi
if [[ "$AER_FIND_MODE" == --compile-only ]]; then exit 0; fi
if [[ ! -x .build/tests/page-find-tests ]]; then
    printf '%s\n' 'Compile the page-find fixture before --run-only.' >&2
    exit 1
fi
.build/tests/page-find-tests

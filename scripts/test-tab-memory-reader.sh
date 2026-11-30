#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_MEMORY_MODE="${1:-}"
case "$AER_MEMORY_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_MEMORY_BINARY="$AER_ROOT/.build/tests/tab-memory-reader-tests"
if [[ "$AER_MEMORY_MODE" != --run-only ]]; then
    mkdir -p .build/tests .build/tab-memory-reader-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library \
        -module-cache-path .build/tab-memory-reader-module-cache -target "$(uname -m)-apple-macos14.0" \
        Tests/TestSupport.swift Sources/TabMemory.swift Tests/TabMemoryReaderTests.swift \
        -framework AppKit -framework WebKit -o "$AER_MEMORY_BINARY"
fi
if [[ "$AER_MEMORY_MODE" != --compile-only ]]; then "$AER_MEMORY_BINARY"; fi

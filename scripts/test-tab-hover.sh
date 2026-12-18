#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$AER_ROOT/scripts/toolchain.sh"
cd "$AER_ROOT"
source scripts/test-swift-sources.sh
AER_HOVER_MODE="${1:-}"
case "$AER_HOVER_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_HOVER_BINARY="$AER_ROOT/.build/tests/tab-hover-tests"
if [[ "$AER_HOVER_MODE" != --run-only ]]; then
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p .build/tests .build/tab-hover-module-cache
    compile_aer_app_test .build/tab-hover-module-cache -D AER_LAYOUT_TESTING Tests/TabHoverTests.swift -o "$AER_HOVER_BINARY"
fi
if [[ "$AER_HOVER_MODE" != --compile-only ]]; then "$AER_HOVER_BINARY"; fi

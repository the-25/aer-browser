#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_HISTORY_CLEAR_MODE="${1:-}"
case "$AER_HISTORY_CLEAR_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { echo 'Unexpected arguments' >&2; exit 2; }
if [[ "$AER_HISTORY_CLEAR_MODE" != --run-only ]]; then
    source "$AER_ROOT/scripts/toolchain.sh"
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p .build/tests .build/download-history-clear-cache
    xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/download-history-clear-cache \
        -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift Sources/AerLocalization.swift Sources/Models.swift Sources/DownloadHistory.swift \
        Sources/CoreStore.swift Sources/AddressResolver.swift Sources/SplitLayout.swift Sources/DownloadRecovery.swift Sources/Downloads.swift \
        Tests/DownloadHistoryClearTests.swift -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework WebKit -framework Security -o .build/tests/download-history-clear-tests
fi
if [[ "$AER_HISTORY_CLEAR_MODE" == --compile-only ]]; then exit 0; fi
if [[ ! -x .build/tests/download-history-clear-tests ]]; then
    echo 'Compile the clear-history fixture before --run-only.' >&2
    exit 1
fi
AER_HISTORY_CLEAR_SERVER="$(mktemp -d "${TMPDIR:-/tmp}/aer-history-clear-server.XXXXXX")"
python3 Tests/download_recovery_server.py "$AER_HISTORY_CLEAR_SERVER" > "$AER_HISTORY_CLEAR_SERVER/server.log" 2>&1 &
AER_HISTORY_CLEAR_PID=$!
cleanup_history_clear() {
    kill "$AER_HISTORY_CLEAR_PID" 2>/dev/null || true
    wait "$AER_HISTORY_CLEAR_PID" 2>/dev/null || true
    rm -rf "$AER_HISTORY_CLEAR_SERVER"
}
trap cleanup_history_clear EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [[ -s "$AER_HISTORY_CLEAR_SERVER/port" ]]; then break; fi
    sleep 0.1
done
if [[ ! -s "$AER_HISTORY_CLEAR_SERVER/port" ]]; then
    cat "$AER_HISTORY_CLEAR_SERVER/server.log" >&2
    echo 'Download fixture server did not become ready.' >&2
    exit 1
fi
.build/tests/download-history-clear-tests "$(cat "$AER_HISTORY_CLEAR_SERVER/port")"

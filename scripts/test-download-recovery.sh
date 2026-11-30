#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
source "$AER_ROOT/scripts/toolchain.sh"
"$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
mkdir -p .build/tests .build/download-recovery-cache
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/download-recovery-cache \
    -target "$(uname -m)-apple-macos14.0" Tests/TestSupport.swift Sources/DownloadRecovery.swift \
    Tests/DownloadRecoveryStoreTests.swift -o .build/tests/download-recovery-store-tests
.build/tests/download-recovery-store-tests
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/download-recovery-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift Sources/AerLocalization.swift Sources/Models.swift Sources/DownloadHistory.swift \
    Sources/CoreStore.swift Sources/AddressResolver.swift Sources/SplitLayout.swift Sources/DownloadRecovery.swift Sources/Downloads.swift \
    Tests/DownloadsRecoveryTests.swift -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework WebKit -framework Security -o .build/tests/download-recovery-tests
AER_RECOVERY_SERVER="$(mktemp -d "$AER_ROOT/.build/tests/download-recovery-server.XXXXXX")"
python3 Tests/download_recovery_server.py "$AER_RECOVERY_SERVER" > "$AER_RECOVERY_SERVER/server.log" 2>&1 &
AER_RECOVERY_PID=$!
cleanup_recovery() {
    kill "$AER_RECOVERY_PID" 2>/dev/null || true
    wait "$AER_RECOVERY_PID" 2>/dev/null || true
    rm -rf "$AER_RECOVERY_SERVER"
}
trap cleanup_recovery EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do if [ -s "$AER_RECOVERY_SERVER/port" ]; then break; fi; sleep 0.1; done
[ -s "$AER_RECOVERY_SERVER/port" ]
.build/tests/download-recovery-tests "$(cat "$AER_RECOVERY_SERVER/port")"

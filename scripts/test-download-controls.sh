#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_DOWNLOAD_CONTROLS_MODE="${1:-}"
case "$AER_DOWNLOAD_CONTROLS_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
if [[ "$AER_DOWNLOAD_CONTROLS_MODE" != --run-only ]]; then
    source "$AER_ROOT/scripts/toolchain.sh"
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p .build/tests .build/download-controls-module-cache
    compile_download_controls() {
        xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/download-controls-module-cache \
            -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
            Tests/TestSupport.swift Sources/AerLocalization.swift Sources/Models.swift Sources/DownloadHistory.swift \
            Sources/CoreStore.swift Sources/AddressResolver.swift Sources/SplitLayout.swift \
            Sources/Theme.swift Sources/AerIcon.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/DownloadsView.swift "$@" \
            -L core/target/release -laer_core -lsqlite3 -liconv \
            -framework AppKit -framework SwiftUI -framework WebKit -framework Security
    }
    compile_download_controls Tests/DownloadsViewTests.swift -o .build/tests/downloads-view-tests
    compile_download_controls Sources/AerGlowButtonStyle.swift Sources/DownloadShelf.swift Tests/DownloadArrivalTests.swift \
        -framework QuartzCore -o .build/tests/download-arrival-tests
fi
if [[ "$AER_DOWNLOAD_CONTROLS_MODE" != --compile-only ]]; then
    .build/tests/downloads-view-tests
    .build/tests/download-arrival-tests
fi

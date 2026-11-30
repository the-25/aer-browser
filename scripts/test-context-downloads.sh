#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_DOWNLOAD_MODE="${1:-}"
case "$AER_DOWNLOAD_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_DOWNLOAD_APP="$AER_ROOT/.build/tests/ContextMenuDownloadTests.app"
if [[ "$AER_DOWNLOAD_MODE" != --run-only ]]; then
    source "$AER_ROOT/scripts/toolchain.sh"
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p "$AER_DOWNLOAD_APP/Contents/MacOS" .build/context-downloads-module-cache
    cp Resources/Info.plist "$AER_DOWNLOAD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_DOWNLOAD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.context-download-tests' "$AER_DOWNLOAD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer context download checks' "$AER_DOWNLOAD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer context download checks' "$AER_DOWNLOAD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable context-download-checks' "$AER_DOWNLOAD_APP/Contents/Info.plist"
    xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/context-downloads-module-cache \
        -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift Sources/AerLocalization.swift Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift \
        Sources/CoreStore.swift Sources/AddressResolver.swift Sources/SplitLayout.swift Sources/Downloads.swift Sources/DownloadRecovery.swift \
        Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/ContextMenuDownloadTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework WebKit -framework Security -o "$AER_DOWNLOAD_APP/Contents/MacOS/context-download-checks"
fi
if [[ "$AER_DOWNLOAD_MODE" == --compile-only ]]; then exit 0; fi
AER_DOWNLOAD_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/context-download-port.XXXXXX")"
python3 Tests/download_server.py "$AER_DOWNLOAD_PORT_FILE" > .build/tests/context-download-server.log 2>&1 &
AER_DOWNLOAD_SERVER_PID=$!
cleanup_download_fixture() {
    kill "$AER_DOWNLOAD_SERVER_PID" 2>/dev/null || true
    wait "$AER_DOWNLOAD_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_DOWNLOAD_PORT_FILE"
}
trap cleanup_download_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_DOWNLOAD_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_DOWNLOAD_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
if [ ! -s "$AER_DOWNLOAD_PORT_FILE" ]; then
    printf '%s\n' 'Download fixture did not start. See .build/tests/context-download-server.log.' >&2
    exit 1
fi
"$AER_DOWNLOAD_APP/Contents/MacOS/context-download-checks" "$(cat "$AER_DOWNLOAD_PORT_FILE")"

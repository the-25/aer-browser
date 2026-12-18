#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
source scripts/test-swift-sources.sh
AER_DIALOG_APP="$AER_ROOT/.build/tests/WebsiteDialogsTests.app"
mkdir -p "$AER_DIALOG_APP/Contents/MacOS" .build/dialog-module-cache
cp Resources/Info.plist "$AER_DIALOG_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_DIALOG_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.website-dialog-tests' "$AER_DIALOG_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer website dialog checks' "$AER_DIALOG_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer website dialog checks' "$AER_DIALOG_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable website-dialog-checks' "$AER_DIALOG_APP/Contents/Info.plist"
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/dialog-module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift Sources/AerLocalization.swift "${AER_BROWSER_MODEL_SOURCES[@]}" \
    Sources/SplitLayout.swift Tests/WebsiteDialogsTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework WebKit -framework Security -o "$AER_DIALOG_APP/Contents/MacOS/website-dialog-checks"
AER_DIALOG_FIXTURE_DIR="$(mktemp -d "$AER_ROOT/.build/tests/website-dialogs.XXXXXX")"
AER_DIALOG_PORT_FILE="$AER_DIALOG_FIXTURE_DIR/port"
python3 Tests/website_upload_manual.py "$AER_DIALOG_FIXTURE_DIR" "$AER_DIALOG_PORT_FILE" > "$AER_DIALOG_FIXTURE_DIR/server.log" 2>&1 &
AER_DIALOG_SERVER_PID=$!
cleanup_dialog_fixture() {
    kill "$AER_DIALOG_SERVER_PID" 2>/dev/null || true
    wait "$AER_DIALOG_SERVER_PID" 2>/dev/null || true
    rm -rf "$AER_DIALOG_FIXTURE_DIR"
}
trap cleanup_dialog_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_DIALOG_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_DIALOG_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
if [ ! -s "$AER_DIALOG_PORT_FILE" ]; then
    cat "$AER_DIALOG_FIXTURE_DIR/server.log" >&2
    exit 1
fi
"$AER_DIALOG_APP/Contents/MacOS/website-dialog-checks" "${1:---all}" "http://127.0.0.1:$(cat "$AER_DIALOG_PORT_FILE")/replacement"

#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_PRIVATE_DOWNLOAD_MODE="${1:---all}"
case "$AER_PRIVATE_DOWNLOAD_MODE" in
    --all|--compile-only|--run-only) ;;
    *) printf '%s\n' 'Usage: test-private-download-lifecycle.sh [--all|--compile-only|--run-only]' >&2; exit 1 ;;
esac
AER_PRIVATE_DOWNLOAD_APP="$AER_ROOT/.build/tests/PrivateDownloadLifecycleTests.app"
AER_PRIVATE_DOWNLOAD_EXE="$AER_PRIVATE_DOWNLOAD_APP/Contents/MacOS/private-download-lifecycle-checks"
if [ "$AER_PRIVATE_DOWNLOAD_MODE" != --run-only ]; then
    source "$AER_ROOT/scripts/toolchain.sh"
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p "$AER_PRIVATE_DOWNLOAD_APP/Contents/MacOS" .build/private-download-module-cache
    cp Resources/Info.plist "$AER_PRIVATE_DOWNLOAD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_PRIVATE_DOWNLOAD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.private-download-lifecycle-tests' "$AER_PRIVATE_DOWNLOAD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer private download lifecycle checks' "$AER_PRIVATE_DOWNLOAD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer private download lifecycle checks' "$AER_PRIVATE_DOWNLOAD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable private-download-lifecycle-checks' "$AER_PRIVATE_DOWNLOAD_APP/Contents/Info.plist"
    AER_PRIVATE_DOWNLOAD_SOURCES=()
    while IFS= read -r AER_PRIVATE_DOWNLOAD_SOURCE; do AER_PRIVATE_DOWNLOAD_SOURCES+=("$AER_PRIVATE_DOWNLOAD_SOURCE"); done < <(rg --files Sources -g '*.swift' | sort)
    xcrun swiftc -swift-version 5 -D AER_EXTERNAL_LINK_TESTING -parse-as-library -module-cache-path .build/private-download-module-cache \
        -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift "${AER_PRIVATE_DOWNLOAD_SOURCES[@]}" Tests/PrivateDownloadLifecycleTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_PRIVATE_DOWNLOAD_EXE"
fi
if [ "$AER_PRIVATE_DOWNLOAD_MODE" = --compile-only ]; then exit 0; fi
if [ ! -x "$AER_PRIVATE_DOWNLOAD_EXE" ]; then
    printf '%s\n' 'Private download lifecycle fixture is not compiled; use --compile-only first.' >&2
    exit 1
fi
AER_PRIVATE_DOWNLOAD_FOLDER="$(mktemp -d "$AER_ROOT/.build/tests/private-download-lifecycle.XXXXXX")"
python3 Tests/download_recovery_server.py "$AER_PRIVATE_DOWNLOAD_FOLDER" > "$AER_PRIVATE_DOWNLOAD_FOLDER/server.log" 2>&1 &
AER_PRIVATE_DOWNLOAD_SERVER_PID=$!
cleanup_private_download_fixture() {
    kill "$AER_PRIVATE_DOWNLOAD_SERVER_PID" 2>/dev/null || true
    wait "$AER_PRIVATE_DOWNLOAD_SERVER_PID" 2>/dev/null || true
    rm -rf "$AER_PRIVATE_DOWNLOAD_FOLDER"
}
trap cleanup_private_download_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_PRIVATE_DOWNLOAD_FOLDER/port" ]; then break; fi
    if ! kill -0 "$AER_PRIVATE_DOWNLOAD_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
if [ ! -s "$AER_PRIVATE_DOWNLOAD_FOLDER/port" ]; then
    cat "$AER_PRIVATE_DOWNLOAD_FOLDER/server.log" >&2
    printf '%s\n' 'Private download loopback fixture did not start.' >&2
    exit 1
fi
AER_PRIVATE_DOWNLOAD_PORT="$(cat "$AER_PRIVATE_DOWNLOAD_FOLDER/port")"
"$AER_PRIVATE_DOWNLOAD_EXE" seed "$AER_PRIVATE_DOWNLOAD_FOLDER" "$AER_PRIVATE_DOWNLOAD_PORT"
test -s "$AER_PRIVATE_DOWNLOAD_FOLDER/seed-passed"
"$AER_PRIVATE_DOWNLOAD_EXE" restore "$AER_PRIVATE_DOWNLOAD_FOLDER" "$AER_PRIVATE_DOWNLOAD_PORT"
test -s "$AER_PRIVATE_DOWNLOAD_FOLDER/restore-passed"
printf '%s\n' 'PASS: real private close/quit cancellation and ordinary pause survive a clean process restart'

#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_PASSWORD_MODE="${1:-}"
case "$AER_PASSWORD_MODE" in
    ""|--compile-only|--run-only) ;;
    *) echo "Usage: $0 [--compile-only|--run-only]" >&2; exit 2 ;;
esac
AER_PASSWORD_APP="$AER_ROOT/.build/tests/PasswordFlowProbe.app"
if [[ "$AER_PASSWORD_MODE" != --run-only ]]; then
    mkdir -p "$AER_PASSWORD_APP/Contents/MacOS" .build/module-cache
    cp Resources/Info.plist "$AER_PASSWORD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_PASSWORD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.password-flow-probe' "$AER_PASSWORD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName PasswordFlowProbe' "$AER_PASSWORD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName PasswordFlowProbe' "$AER_PASSWORD_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable password-flow-probe' "$AER_PASSWORD_APP/Contents/Info.plist"
    xcrun swiftc -swift-version 5 -D AER_EXTERNAL_LINK_TESTING -parse-as-library \
        -module-cache-path .build/module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h Tests/TestSupport.swift Sources/*.swift Tests/PasswordFlowProbe.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security \
        -o "$AER_PASSWORD_APP/Contents/MacOS/password-flow-probe"
fi
if [[ "$AER_PASSWORD_MODE" == --compile-only ]]; then exit 0; fi
AER_PASSWORD_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/password-flow-port.XXXXXX")"
python3 Tests/password_form_server.py "$AER_PASSWORD_PORT_FILE" > .build/tests/password-flow-server.log 2>&1 &
AER_PASSWORD_SERVER_PID=$!
cleanup_password_flow() {
    kill "$AER_PASSWORD_SERVER_PID" 2>/dev/null || true
    wait "$AER_PASSWORD_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_PASSWORD_PORT_FILE"
}
trap cleanup_password_flow EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [[ -s "$AER_PASSWORD_PORT_FILE" ]]; then break; fi
    sleep 0.1
done
[[ -s "$AER_PASSWORD_PORT_FILE" ]] || { echo 'Password UI server failed to start' >&2; exit 1; }
"$AER_PASSWORD_APP/Contents/MacOS/password-flow-probe" "$(cat "$AER_PASSWORD_PORT_FILE")"

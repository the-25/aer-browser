#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$AER_ROOT/scripts/toolchain.sh"
cd "$AER_ROOT"
mkdir -p .build/tests .build/module-cache
# The LaunchServices child has a fresh identity and must not need Desktop TCC
# access merely to open its own test SQLite database or write its receipt.
AER_EXTERNAL_TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aer-external-launch.XXXXXX")"
AER_EXTERNAL_APP_DIR="$(mktemp -d "$AER_ROOT/.build/tests/external-launch-app.XXXXXX")"
AER_EXTERNAL_TEST_APP="$AER_EXTERNAL_APP_DIR/ExternalLaunchTests.app"
AER_LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
cleanup_external_fixture() {
    if [ -f "$AER_EXTERNAL_TEST_DIR/fixture.pid" ]; then
        AER_EXTERNAL_TEST_PID="$(cat "$AER_EXTERNAL_TEST_DIR/fixture.pid")"
        AER_EXTERNAL_TEST_COMMAND="$(ps -p "$AER_EXTERNAL_TEST_PID" -o command= 2>/dev/null || true)"
        case "$AER_EXTERNAL_TEST_COMMAND" in
            "$AER_EXTERNAL_TEST_APP/Contents/MacOS/external-launch-tests"*)
                kill "$AER_EXTERNAL_TEST_PID" 2>/dev/null || true ;;
        esac
    fi
    "$AER_LSREGISTER" -u "$AER_EXTERNAL_TEST_APP" >/dev/null 2>&1 || true
    if [ -f "$AER_EXTERNAL_TEST_DIR/report.json" ]; then
        cp "$AER_EXTERNAL_TEST_DIR/report.json" "$AER_ROOT/.build/tests/external-launch-report.json"
    fi
    rm -rf "$AER_EXTERNAL_TEST_DIR"
    rm -rf "$AER_EXTERNAL_APP_DIR"
}
trap cleanup_external_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
"$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
AER_EXTERNAL_SWIFT_SOURCES=()
while IFS= read -r AER_EXTERNAL_SOURCE; do
    AER_EXTERNAL_SWIFT_SOURCES+=("$AER_EXTERNAL_SOURCE")
done < <(rg --files Sources -g '*.swift' | sort)
xcrun swiftc -swift-version 5 -D AER_EXTERNAL_LINK_TESTING -parse-as-library \
    -module-cache-path "$AER_ROOT/.build/module-cache" -target "$(uname -m)-apple-macos14.0" \
    -import-objc-header core/include/aer_core.h "${AER_EXTERNAL_SWIFT_SOURCES[@]}" Tests/ExternalLaunchTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security \
    -o "$AER_EXTERNAL_TEST_DIR/launch-runner"
mkdir -p "$AER_EXTERNAL_TEST_APP/Contents/MacOS" "$AER_EXTERNAL_TEST_APP/Contents/Resources"
cp "$AER_EXTERNAL_TEST_DIR/launch-runner" "$AER_EXTERNAL_TEST_APP/Contents/MacOS/external-launch-tests"
python3 - "$AER_ROOT/Resources/Info.plist" "$AER_EXTERNAL_TEST_APP" "$AER_EXTERNAL_TEST_DIR" <<'PY'
import json
import pathlib
import plistlib
import sys
import uuid

source, app, directory = map(pathlib.Path, sys.argv[1:])
with source.open('rb') as stream:
    info = plistlib.load(stream)
info.update(CFBundleIdentifier='dev.aer.external-launch-tests.' + uuid.uuid4().hex,
            CFBundleName='aer external link checks',
            CFBundleDisplayName='aer external link checks',
            CFBundleExecutable='external-launch-tests')
with (app / 'Contents/Info.plist').open('wb') as stream:
    plistlib.dump(info, stream)
(app / 'Contents/Resources/external-launch.json').write_text(json.dumps({'directory': str(directory)}))
PY
codesign --force --sign - "$AER_EXTERNAL_TEST_APP"
"$AER_LSREGISTER" -f "$AER_EXTERNAL_TEST_APP"
"$AER_EXTERNAL_TEST_DIR/launch-runner" --run "$AER_EXTERNAL_TEST_APP" "$AER_EXTERNAL_TEST_DIR"

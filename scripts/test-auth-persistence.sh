#!/bin/bash
# Compile freely; execution needs explicit authorization to make one disposable
# named persistent WebKit store, an exception to AGENTS.md. Never run via test.sh.
set -euo pipefail
AER_PERSISTENCE_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_PERSISTENCE_ROOT"
AER_PERSISTENCE_MODE="${1:-}"
AER_PERSISTENCE_RUN_ONLY=false
case "$AER_PERSISTENCE_MODE" in
    --compile-only) [[ $# == 1 ]] || { echo 'Unexpected arguments' >&2; exit 2; } ;;
    --persistent-restart)
        if [[ $# == 2 && "$2" == --run-only ]]; then AER_PERSISTENCE_RUN_ONLY=true
        elif [[ $# != 1 ]]; then echo 'Unexpected arguments' >&2; exit 2
        fi
        ;;
    *) echo "Usage: $0 --compile-only | --persistent-restart [--run-only]" >&2; exit 2 ;;
esac
AER_PERSISTENCE_APP="$AER_PERSISTENCE_ROOT/.build/tests/AuthPersistenceTests.app"
if [[ "$AER_PERSISTENCE_RUN_ONLY" == false ]]; then
    AER_ROOT="$AER_PERSISTENCE_ROOT"
    source "$AER_PERSISTENCE_ROOT/scripts/toolchain.sh"
    "$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
    mkdir -p "$AER_PERSISTENCE_APP/Contents/MacOS" .build/auth-persistence-module-cache
    cp Resources/Info.plist "$AER_PERSISTENCE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_PERSISTENCE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.auth-persistence-tests' "$AER_PERSISTENCE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer auth persistence checks' "$AER_PERSISTENCE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer auth persistence checks' "$AER_PERSISTENCE_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable auth-persistence-checks' "$AER_PERSISTENCE_APP/Contents/Info.plist"
    xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/auth-persistence-module-cache \
        -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
        Tests/TestSupport.swift Sources/AerLocalization.swift Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift \
        Sources/CoreStore.swift Sources/AddressResolver.swift Sources/SplitLayout.swift Sources/Downloads.swift Sources/DownloadRecovery.swift \
        Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/AuthPersistenceTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework WebKit -framework Security -o "$AER_PERSISTENCE_APP/Contents/MacOS/auth-persistence-checks"
fi
if [[ "$AER_PERSISTENCE_MODE" == --compile-only ]]; then exit 0; fi
if [[ ! -x "$AER_PERSISTENCE_APP/Contents/MacOS/auth-persistence-checks" ]]; then
    echo 'Compile the persistence fixture before --run-only.' >&2
    exit 1
fi

AER_PERSISTENCE_UUID="$(uuidgen)"
AER_PERSISTENCE_DIRECTORY="$(mktemp -d "$(getconf DARWIN_USER_TEMP_DIR)aer-auth-persistence.$AER_PERSISTENCE_UUID.XXXXXX")"
printf '%s\n' "$AER_PERSISTENCE_UUID" > "$AER_PERSISTENCE_DIRECTORY/owner-uuid"
AER_PERSISTENCE_INSTALL="$AER_PERSISTENCE_DIRECTORY/Fixture.app"
AER_PERSISTENCE_BINARY="$AER_PERSISTENCE_INSTALL/Contents/MacOS/auth-persistence-checks"
AER_PERSISTENCE_SERVER_PID=""
AER_PERSISTENCE_PORT=0
cleanup_auth_persistence() {
    local fixture_status=$?
    local cleanup_binary="$AER_PERSISTENCE_BINARY"
    trap - EXIT
    if [[ ! -x "$cleanup_binary" && -x "$AER_PERSISTENCE_DIRECTORY/Previous.app/Contents/MacOS/auth-persistence-checks" ]]; then
        cleanup_binary="$AER_PERSISTENCE_DIRECTORY/Previous.app/Contents/MacOS/auth-persistence-checks"
    fi
    if [[ -x "$cleanup_binary" ]]; then
        if ! "$cleanup_binary" --persistent-restart cleanup "$AER_PERSISTENCE_UUID" "$AER_PERSISTENCE_DIRECTORY" "$AER_PERSISTENCE_PORT"; then
            fixture_status=1
            echo "Scoped WebKit cleanup failed; preserved ownership proof at $AER_PERSISTENCE_DIRECTORY" >&2
        fi
    elif [[ -f "$AER_PERSISTENCE_DIRECTORY/store-created-by-fixture" ]]; then
        fixture_status=1
        echo "Cleanup helper unavailable; preserved ownership proof at $AER_PERSISTENCE_DIRECTORY" >&2
    fi
    if [[ -n "$AER_PERSISTENCE_SERVER_PID" ]]; then
        kill "$AER_PERSISTENCE_SERVER_PID" 2>/dev/null || true
        wait "$AER_PERSISTENCE_SERVER_PID" 2>/dev/null || true
    fi
    if [[ "$fixture_status" == 0 || ! -f "$AER_PERSISTENCE_DIRECTORY/store-created-by-fixture" ]]; then
        rm -rf "$AER_PERSISTENCE_DIRECTORY"
    else
        echo "Fixture failed; temporary diagnostics remain at $AER_PERSISTENCE_DIRECTORY" >&2
    fi
    exit "$fixture_status"
}
trap cleanup_auth_persistence EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
cp -R "$AER_PERSISTENCE_APP" "$AER_PERSISTENCE_INSTALL"
python3 Tests/auth_session_server.py "$AER_PERSISTENCE_DIRECTORY/port" > "$AER_PERSISTENCE_DIRECTORY/server.log" 2>&1 &
AER_PERSISTENCE_SERVER_PID=$!
for _ in $(seq 1 50); do
    if [[ -s "$AER_PERSISTENCE_DIRECTORY/port" ]]; then break; fi
    if ! kill -0 "$AER_PERSISTENCE_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
if [[ ! -s "$AER_PERSISTENCE_DIRECTORY/port" ]]; then
    echo "Loopback fixture did not start; see $AER_PERSISTENCE_DIRECTORY/server.log" >&2
    exit 1
fi
AER_PERSISTENCE_PORT="$(cat "$AER_PERSISTENCE_DIRECTORY/port")"
"$AER_PERSISTENCE_BINARY" --persistent-restart seed "$AER_PERSISTENCE_UUID" "$AER_PERSISTENCE_DIRECTORY" "$AER_PERSISTENCE_PORT"

# Replace only our temporary helper installation. The bundle identifier and
# executable name stay fixed, as during an app update; no user app is touched.
cp -R "$AER_PERSISTENCE_APP" "$AER_PERSISTENCE_DIRECTORY/Replacement.app"
/usr/libexec/PlistBuddy -c 'Set :CFBundleVersion 2' "$AER_PERSISTENCE_DIRECTORY/Replacement.app/Contents/Info.plist"
mv "$AER_PERSISTENCE_INSTALL" "$AER_PERSISTENCE_DIRECTORY/Previous.app"
mv "$AER_PERSISTENCE_DIRECTORY/Replacement.app" "$AER_PERSISTENCE_INSTALL"
"$AER_PERSISTENCE_BINARY" --persistent-restart verify "$AER_PERSISTENCE_UUID" "$AER_PERSISTENCE_DIRECTORY" "$AER_PERSISTENCE_PORT"
"$AER_PERSISTENCE_BINARY" --persistent-restart verify-logout "$AER_PERSISTENCE_UUID" "$AER_PERSISTENCE_DIRECTORY" "$AER_PERSISTENCE_PORT"

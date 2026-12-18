#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
source scripts/test-swift-sources.sh
AER_TAB_COMMANDS_APP="$AER_ROOT/.build/tests/TabCommandsTests.app"
mkdir -p "$AER_TAB_COMMANDS_APP/Contents/MacOS" .build/tab-commands-module-cache
cp Resources/Info.plist "$AER_TAB_COMMANDS_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_TAB_COMMANDS_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-commands-tests' "$AER_TAB_COMMANDS_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer tab command checks' "$AER_TAB_COMMANDS_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer tab command checks' "$AER_TAB_COMMANDS_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-command-checks' "$AER_TAB_COMMANDS_APP/Contents/Info.plist"
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/tab-commands-module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift Sources/AerLocalization.swift "${AER_BROWSER_MODEL_SOURCES[@]}" \
    Sources/SplitLayout.swift Tests/TabCommandsTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_TAB_COMMANDS_APP/Contents/MacOS/tab-command-checks"
"$AER_TAB_COMMANDS_APP/Contents/MacOS/tab-command-checks"

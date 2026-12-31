#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_SETTINGS_APP="$AER_ROOT/.build/tests/SettingsWindowTests.app"
mkdir -p "$AER_SETTINGS_APP/Contents/MacOS" .build/module-cache
mkdir -p "$AER_SETTINGS_APP/Contents/Resources"
cp Resources/Brand/*.svg "$AER_SETTINGS_APP/Contents/Resources/"
cp Resources/Info.plist "$AER_SETTINGS_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_SETTINGS_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.settings-window-tests' "$AER_SETTINGS_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName SettingsWindowTests' "$AER_SETTINGS_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName SettingsWindowTests' "$AER_SETTINGS_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable settings-window-checks' "$AER_SETTINGS_APP/Contents/Info.plist"
AER_SETTINGS_SOURCES=()
while IFS= read -r AER_SETTINGS_SOURCE; do AER_SETTINGS_SOURCES+=("$AER_SETTINGS_SOURCE"); done < <(rg --files Sources -g '*.swift' | sort)
EXTRA_FLAGS=()
if [[ "${1:-}" == --tab-strip-setting ]]; then
    EXTRA_FLAGS=(-whole-module-optimization)
    export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
fi
# SettingsWindowTests gates gesture checks separately from the release feature flag.
xcrun swiftc ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} -swift-version 5 -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING -D AER_RELEASE_FEATURES -D AER_TAB_OVERVIEW_TESTING -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift "${AER_SETTINGS_SOURCES[@]}" Tests/SettingsWindowTests.swift Tests/HomeColorRenderTrace.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security \
    -o "$AER_SETTINGS_APP/Contents/MacOS/settings-window-checks"
if [[ "${1:-}" == --tab-strip-setting ]]; then
    "$AER_SETTINGS_APP/Contents/MacOS/settings-window-checks" --tab-strip-setting
    exit 0
fi
if [[ "${1:-}" == --home-color-focus-render ]]; then
    "$AER_SETTINGS_APP/Contents/MacOS/settings-window-checks" --home-color-only --home-color-focus-render
    exit 0
fi
if [[ "${1:-}" == --home-color-render ]]; then
    "$AER_SETTINGS_APP/Contents/MacOS/settings-window-checks" --home-color-only --home-color-render
    exit 0
fi
if [[ "${1:-}" != --home-color-only ]]; then
    "$AER_SETTINGS_APP/Contents/MacOS/settings-window-checks"
    "$AER_SETTINGS_APP/Contents/MacOS/settings-window-checks" --settings-tab
fi
"$AER_SETTINGS_APP/Contents/MacOS/settings-window-checks" --home-color-only
"$AER_SETTINGS_APP/Contents/MacOS/settings-window-checks" --home-color-only --settings-tab

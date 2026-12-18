#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$AER_ROOT/scripts/toolchain.sh"
cd "$AER_ROOT"
AER_BUILD_FLAGS=()
case "${1:-}" in
    '') AER_BUILD_FLAGS=(-D AER_RELEASE_FEATURES) ;;
    --preview) AER_BUILD_FLAGS=(-D AER_BUILD_PREVIEW) ;;
    *) printf 'Usage: %s [--preview]\n' "$0" >&2; exit 2 ;;
esac
"$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
mkdir -p build/aer.app/Contents/MacOS build/aer.app/Contents/Resources .build/module-cache
xcrun swiftc -swift-version 5 -O -whole-module-optimization -parse-as-library \
    ${AER_BUILD_FLAGS[@]+"${AER_BUILD_FLAGS[@]}"} \
    -module-name Aer -module-cache-path "$AER_ROOT/.build/module-cache" \
    -target "$(uname -m)-apple-macos14.0" \
    -import-objc-header core/include/aer_core.h Sources/*.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security \
    -Xlinker -dead_strip -o build/aer.app/Contents/MacOS/aer
cp Resources/Info.plist build/aer.app/Contents/Info.plist
if [[ "${1:-}" == --preview ]]; then
    /usr/libexec/PlistBuddy \
        -c 'Set :CFBundleIdentifier dev.aer.build-preview' \
        -c 'Set :CFBundleName aer Build Preview' \
        -c 'Set :CFBundleDisplayName aer Build Preview' \
        -c 'Delete :CFBundleURLTypes' build/aer.app/Contents/Info.plist
fi
cp Resources/ThirdPartyNotices.txt build/aer.app/Contents/Resources/ThirdPartyNotices.txt
cp Resources/Brand/aer.icns build/aer.app/Contents/Resources/aer.icns
cp -R Resources/ImportBrowserIcons build/aer.app/Contents/Resources/
if [[ -f Resources/setup-guide.mp4 ]]; then
    cp Resources/setup-guide.mp4 build/aer.app/Contents/Resources/
else
    rm -f build/aer.app/Contents/Resources/setup-guide.mp4
fi
strip -x build/aer.app/Contents/MacOS/aer
codesign --force --sign - build/aer.app
printf '%s\n' "Готово: $AER_ROOT/build/aer.app"

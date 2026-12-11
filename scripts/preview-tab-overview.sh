#!/bin/bash
# Demo window: six sample tabs and the real tab overview.
# Pinch on the trackpad, Shift-Command-\ to toggle, Escape to leave, Command-T for a new tab.
# Needs the Rust core: run scripts/build.sh once first.
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
APP="$AER_ROOT/.build/Aer Tab Overview Demo.app"
BINARY="$APP/Contents/MacOS/aer-tab-overview-demo"
mkdir -p "$APP/Contents/MacOS" .build/preview-module-cache
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.aer.tab-overview-demo</string>
<key>CFBundleName</key><string>aer Tab Overview Demo</string>
<key>CFBundleExecutable</key><string>aer-tab-overview-demo</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>NSHighResolutionCapable</key><true/>
<key>CADisableMinimumFrameDurationOnPhone</key><true/>
</dict></plist>
PLIST
xcrun swiftc -swift-version 5 -O -parse-as-library -D AER_EXTERNAL_LINK_TESTING \
    -module-cache-path .build/preview-module-cache -target "$(uname -m)-apple-macos14.0" \
    -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TabOverviewDemo.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$BINARY"
codesign --force --sign - "$APP"
[[ "${1:-}" == --compile-only ]] || "$BINARY"

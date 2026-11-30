#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_PRINT_APP="$AER_ROOT/.build/tests/PagePrintingTests.app"
AER_PRINT_MODE="${1:---all}"
case "$AER_PRINT_MODE" in
    --all|--compile-only|--run-only) ;;
    *) printf '%s\n' 'Expected --compile-only or --run-only.' >&2; exit 1 ;;
esac
if [ "$AER_PRINT_MODE" != --run-only ]; then
    mkdir -p "$AER_PRINT_APP/Contents/MacOS" .build/page-printing-module-cache
    cp Resources/Info.plist "$AER_PRINT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_PRINT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.page-printing-tests' "$AER_PRINT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName aer printing checks' "$AER_PRINT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer printing checks' "$AER_PRINT_APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable page-printing-checks' "$AER_PRINT_APP/Contents/Info.plist"
    xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/page-printing-module-cache \
        -target "$(uname -m)-apple-macos14.0" \
        Tests/TestSupport.swift Sources/PagePrinting.swift Tests/PagePrintingTests.swift \
        -framework AppKit -framework WebKit -framework PDFKit \
        -o "$AER_PRINT_APP/Contents/MacOS/page-printing-checks"
fi
if [ "$AER_PRINT_MODE" != --compile-only ]; then
    "$AER_PRINT_APP/Contents/MacOS/page-printing-checks" "${2:---all}"
fi

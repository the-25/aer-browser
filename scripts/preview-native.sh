#!/bin/bash
set -euo pipefail
AER_PREVIEW_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_PREVIEW_ROOT"
AER_PREVIEW_MODE="${1:-}"
case "$AER_PREVIEW_MODE" in ''|--compile-only|--run-only) ;; *) exit 2 ;; esac
AER_PREVIEW_APP="$AER_PREVIEW_ROOT/.build/Aer Design Preview.app"
AER_PREVIEW_BINARY="$AER_PREVIEW_APP/Contents/MacOS/aer-design-preview"
if [[ "$AER_PREVIEW_MODE" != --run-only ]]; then
    mkdir -p "$AER_PREVIEW_APP/Contents/MacOS" "$AER_PREVIEW_APP/Contents/Resources/PreviewIcons" .build/preview-module-cache
    python3 - "$AER_PREVIEW_ROOT" "$AER_PREVIEW_APP" <<'PY'
from pathlib import Path
import sys, plistlib, shutil
root, app=map(Path,sys.argv[1:])
info=plistlib.loads((root/'Resources/Info.plist').read_bytes())
for key in ('CFBundleURLTypes','CFBundleDocumentTypes'): info.pop(key,None)
info.update(CFBundleIdentifier='dev.aer.design-preview',CFBundleName='aer Design Preview',CFBundleDisplayName='aer Design Preview',CFBundleExecutable='aer-design-preview')
(app/'Contents/Info.plist').write_bytes(plistlib.dumps(info))
for icon in (root/'.build/native-preview-icons').glob('*.png'):
    shutil.copy2(icon,app/'Contents/Resources/PreviewIcons'/icon.name)
PY
    xcrun swiftc -swift-version 5 -O -parse-as-library -D AER_EXTERNAL_LINK_TESTING \
        -module-cache-path .build/preview-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h Sources/*.swift Tests/NativeDesignPreview.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -o "$AER_PREVIEW_BINARY"
    codesign --force --sign - "$AER_PREVIEW_APP"
fi
if [[ "$AER_PREVIEW_MODE" != --compile-only ]]; then "$AER_PREVIEW_BINARY"; fi

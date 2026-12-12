#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
app="$root/.build/tests/AerDockReplay.app"
exe="$app/Contents/MacOS/aer-dock-replay"
if [[ "${1:-}" != "--run-only" ]]; then
    mkdir -p "$app/Contents/MacOS" .build/module-cache
    cp Resources/Info.plist "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.isolated-dock-replay' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleName Aer Isolated Dock Replay' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName Aer Isolated Dock Replay' "$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable aer-dock-replay' "$app/Contents/Info.plist"
    xcrun swiftc -swift-version 5 -O -whole-module-optimization -D AER_EXTERNAL_LINK_TESTING -D AER_BUILD_PREVIEW -D AER_LAYOUT_TESTING \
        -parse-as-library -module-name Aer -module-cache-path .build/module-cache \
        -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
        Sources/*.swift Tests/TestSupport.swift Tests/ToolbarDockReplay.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -framework ScreenCaptureKit \
        -Xlinker -dead_strip -o "$exe"
    codesign --force --sign - "$app"
else
    shift
fi
if [[ "${1:-}" == "--compile-only" ]]; then exit 0; fi
fixture="$(mktemp -d -t aer-dock-loopback)"
theme='#f8fafd'
body='#f6f8fb'
for arg in "$@"; do
    case "$arg" in
        --dark) theme='#201f27'; body='#1d1c24' ;;
        --mixed) theme='#f8fafd' ;;
    esac
done
cat > "$fixture/index.html" <<HTML
<!doctype html><html><head><meta charset="utf-8"><meta name="theme-color" content="$theme"><title>Aer Dock Replay</title></head><body style="margin:0;background:$body;min-height:2000px"></body></html>
HTML
python3 -u - "$fixture" <<'PY' &
import http.server, pathlib, sys
root=pathlib.Path(sys.argv[1])
class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self,*args,**kwargs): super().__init__(*args,directory=str(root),**kwargs)
    def log_message(self,*_): pass
server=http.server.ThreadingHTTPServer(("127.0.0.1",0), Handler)
(root/"port").write_text(str(server.server_port))
server.serve_forever()
PY
fixture_pid=$!
trap 'kill "$fixture_pid" 2>/dev/null || true; wait "$fixture_pid" 2>/dev/null || true; rm -f "$fixture/index.html" "$fixture/port"; rmdir "$fixture"' EXIT
for _ in {1..80}; do [[ -s "$fixture/port" ]] && break; sleep 0.025; done
export AER_DOCK_REPLAY_PAGE="http://127.0.0.1:$(cat "$fixture/port")/"
"$exe" "$@"

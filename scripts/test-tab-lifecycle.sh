#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
AER_LIFECYCLE_APP="$AER_ROOT/.build/tests/TabLifecycleTests.app"
mkdir -p "$AER_LIFECYCLE_APP/Contents/MacOS" .build/module-cache
AER_LIFECYCLE_PORT_FILE="$(mktemp "$AER_ROOT/.build/tests/tab-lifecycle-port.XXXXXX")"
python3 - "$AER_LIFECYCLE_PORT_FILE" > .build/tests/tab-lifecycle-server.log 2>&1 <<'PYTHON' &
import http.server
import pathlib
import sys
import time

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/delayed-icon.svg':
            time.sleep(1.5)
            body = b'<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16"><rect width="16" height="16" fill="#445566"/></svg>'
            mime = 'image/svg+xml'
        elif self.path == '/favicon.ico':
            self.send_error(404)
            return
        else:
            icon = '<link rel="icon" href="/delayed-icon.svg">' if self.path == '/late-icon' else ''
            body = ('<!doctype html><html><head><title>Lifecycle fixture</title>' + icon +
                    '<style>html {scroll-behavior:auto} body {margin:0;height:10000px}</style>'
                    '</head><body>Local tab lifecycle fixture</body></html>').encode()
            mime = 'text/html; charset=utf-8'
        self.send_response(200)
        self.send_header('Content-Type', mime)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass
    def log_message(self, *_):
        pass

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
pathlib.Path(sys.argv[1]).write_text(str(server.server_port))
server.serve_forever()
PYTHON
AER_LIFECYCLE_SERVER_PID=$!
cleanup_lifecycle_fixture() {
    kill "$AER_LIFECYCLE_SERVER_PID" 2>/dev/null || true
    wait "$AER_LIFECYCLE_SERVER_PID" 2>/dev/null || true
    rm -f "$AER_LIFECYCLE_PORT_FILE"
}
trap cleanup_lifecycle_fixture EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
for _ in $(seq 1 50); do
    if [ -s "$AER_LIFECYCLE_PORT_FILE" ]; then break; fi
    if ! kill -0 "$AER_LIFECYCLE_SERVER_PID" 2>/dev/null; then break; fi
    sleep 0.1
done
test -s "$AER_LIFECYCLE_PORT_FILE"
cp Resources/Info.plist "$AER_LIFECYCLE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Delete :CFBundleURLTypes' "$AER_LIFECYCLE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier dev.aer.tab-lifecycle-tests' "$AER_LIFECYCLE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName aer tab-lifecycle checks' "$AER_LIFECYCLE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleDisplayName aer tab-lifecycle checks' "$AER_LIFECYCLE_APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable tab-lifecycle-checks' "$AER_LIFECYCLE_APP/Contents/Info.plist"
AER_LIFECYCLE_SOURCES=()
while IFS= read -r AER_LIFECYCLE_SOURCE; do AER_LIFECYCLE_SOURCES+=("$AER_LIFECYCLE_SOURCE"); done < <(rg --files Sources -g '*.swift' | sort)
xcrun swiftc -swift-version 5 -D AER_EXTERNAL_LINK_TESTING -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift "${AER_LIFECYCLE_SOURCES[@]}" Tests/TabLifecycleTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security \
    -o "$AER_LIFECYCLE_APP/Contents/MacOS/tab-lifecycle-checks"
"$AER_LIFECYCLE_APP/Contents/MacOS/tab-lifecycle-checks" "$(cat "$AER_LIFECYCLE_PORT_FILE")"

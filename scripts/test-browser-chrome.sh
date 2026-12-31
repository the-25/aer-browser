#!/bin/bash
set -euo pipefail
AER_CHROME_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_CHROME_ROOT"
AER_CHROME_MODE="${1:-}"
case "$AER_CHROME_MODE" in ''|--welcome-only|--toolbar-visibility-only|--compile-only|--run-only|--capture-only|--sidebar-toolbar-only|--run-sidebar-toolbar-only) ;; *) exit 2 ;; esac
AER_CHROME_BINARY="$AER_CHROME_ROOT/.build/tests/browser-chrome-checks"
AER_CHROME_FLAGS=()
if [[ "${AER_PEEK_POCKET:-}" == 1 ]]; then
    AER_CHROME_FLAGS=(-D AER_MUSIC_TESTING)
    AER_CHROME_BINARY="$AER_CHROME_BINARY-pocket"
fi
if [[ "$AER_CHROME_MODE" == --run-sidebar-toolbar-only ]]; then
    AER_CHROME_MODE=--sidebar-toolbar-only
elif [[ "$AER_CHROME_MODE" != --run-only && "$AER_CHROME_MODE" != --capture-only ]]; then
    mkdir -p .build/tests .build/chrome-module-cache
    xcrun swiftc -swift-version 5 -parse-as-library -D AER_EXTERNAL_LINK_TESTING -D AER_LAYOUT_TESTING -D AER_BACK_HISTORY_TESTING \
        ${AER_CHROME_FLAGS[@]+"${AER_CHROME_FLAGS[@]}"} \
        -module-cache-path .build/chrome-module-cache -target "$(uname -m)-apple-macos14.0" \
        -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/BrowserChromeTests.swift \
        -L core/target/release -laer_core -lsqlite3 -liconv \
        -framework AppKit -framework SwiftUI -framework WebKit -framework Security -framework ScreenCaptureKit -o "$AER_CHROME_BINARY"
fi
if [[ "$AER_CHROME_MODE" == --compile-only ]]; then exit 0; fi
if [[ "$AER_CHROME_MODE" == --welcome-only ]]; then
    "$AER_CHROME_BINARY" --welcome-only
    exit 0
fi
if [[ "$AER_CHROME_MODE" == --capture-only ]]; then
    "$AER_CHROME_BINARY" --capture-only
    exit 0
fi

AER_CHROME_FIXTURE="$(mktemp -d)"
python3 -u - "$AER_CHROME_FIXTURE/port" "$AER_CHROME_ROOT/scripts/back-history-demo.py" <<'PYTHON' &
import collections
import http.server
import json
import pathlib
import runpy
import sys
import threading
import urllib.parse

hits = collections.Counter()
hits_lock = threading.Lock()
history_document = runpy.run_path(sys.argv[2])["history_document"]

class Fixture(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        content_type = "text/html"
        history_demo = history_document(self.path)
        if history_demo is not None:
            body = history_demo
        elif path == "/background-counts":
            with hits_lock:
                body = json.dumps(hits).encode()
            content_type = "application/json"
        else:
            if path.startswith("/background-"):
                with hits_lock:
                    hits[path] += 1
            if path == "/dock-first":
                body = b"<!doctype html><title>First site</title><p>Visible page content</p>"
            elif path == "/background-guide":
                body = b"""<!doctype html><meta charset=utf-8><title>Background link fixture</title>
                    <p><a id=first href="/background-first">Open background one</a></p>
                    <p><a id=second href="/background-second">Open background two</a></p>
                    <p><a id=popup href="/background-popup" target="_blank" rel="opener">Open related window</a></p>
                    <p><a id=foreground href="/background-foreground">Open in this tab</a></p>
                    <p><a id=split href="/background-split">Open background for split</a></p>
                    <p><a id=default href="/background-default">Open with preference off</a></p>"""
            elif path in ("/background-first", "/background-second", "/background-split"):
                body = b"<!doctype html><title>Deferred tab loaded</title><link rel=icon href='/background-icon'>"
            elif path == "/background-popup":
                body = b"<!doctype html><title>Popup</title><script>document.title = window.opener ? 'Related popup' : 'Detached popup';</script>"
            elif path == "/background-icon":
                content_type = "image/x-icon"
                body = b"not an icon"
            else:
                body = b"<!doctype html><title>Toolbar navigation fixture</title>"
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        if history_demo is not None:
            self.send_header("X-Aer-History-Demo", "snapshot")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass

server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Fixture)
pathlib.Path(sys.argv[1]).write_text(str(server.server_port))
server.serve_forever()
PYTHON
AER_CHROME_FIXTURE_PID=$!
cleanup_chrome_fixture() {
    kill "$AER_CHROME_FIXTURE_PID" 2>/dev/null || true
    wait "$AER_CHROME_FIXTURE_PID" 2>/dev/null || true
    rm -f "$AER_CHROME_FIXTURE/port"
    rmdir "$AER_CHROME_FIXTURE"
}
trap cleanup_chrome_fixture EXIT
for ((i=0;i<100;i++)); do
    [[ -s "$AER_CHROME_FIXTURE/port" ]] && break
    sleep 0.02
done
export AER_TOOLBAR_FIXTURE_URL="http://127.0.0.1:$(cat "$AER_CHROME_FIXTURE/port")"
if [[ "$AER_CHROME_MODE" == --toolbar-visibility-only ]]; then
    "$AER_CHROME_BINARY" --toolbar-visibility-only
    exit 0
fi
if [[ "$AER_CHROME_MODE" != --sidebar-toolbar-only ]]; then
    "$AER_CHROME_BINARY"
fi
"$AER_CHROME_BINARY" --sidebar-toolbar-only
"$AER_CHROME_BINARY" --sidebar-toolbar-only --private-window

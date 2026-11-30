#!/bin/bash
set -euo pipefail
AER_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$AER_ROOT"
mkdir -p .build/tests .build/module-cache
xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path .build/module-cache \
    -target "$(uname -m)-apple-macos14.0" -import-objc-header core/include/aer_core.h \
    Tests/TestSupport.swift Sources/AerLocalization.swift Sources/BrowserImport.swift Sources/Models.swift Sources/DownloadHistory.swift Sources/CoreStore.swift Sources/AddressResolver.swift \
    Sources/SplitLayout.swift Sources/Downloads.swift Sources/DownloadRecovery.swift Sources/ContentBlocker.swift Sources/TabMemory.swift Sources/BrowserImportTabs.swift Sources/BrowserImportSecrets.swift Sources/BrowserMigration.swift Sources/BrowserModel.swift Sources/PasswordStore.swift Sources/PasswordAutofill.swift Sources/PasswordManager.swift Sources/PageFind.swift Sources/PagePrinting.swift Sources/WebPage.swift Sources/SiteIcon.swift Tests/TabSleepActivityTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework WebKit -framework Security -o .build/tests/tab-sleep-activity-tests
if [[ "${AER_COMPILE_ONLY:-0}" == "1" ]]; then exit 0; fi
python3 -u - .build/tests/tab-sleep-activity-port <<'PY' &
import http.server, io, pathlib, sys, wave
html = b'''<!doctype html><title>Sleep fixture</title><body style="min-height:4000px"><input value=""><textarea></textarea><div contenteditable="true"></div></body>'''
buffer = io.BytesIO()
with wave.open(buffer, 'wb') as audio:
    audio.setnchannels(1); audio.setsampwidth(2); audio.setframerate(8000); audio.writeframes(b'\x00\x00' * 8000)
silence = buffer.getvalue()
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = silence if self.path == '/silence.wav' else html
        content_type = 'audio/wav' if self.path == '/silence.wav' else 'text/html'
        self.send_response(200); self.send_header('Content-Type',content_type); self.send_header('Content-Length',str(len(body))); self.end_headers(); self.wfile.write(body)
    def do_POST(self):
        self.rfile.read(int(self.headers.get('Content-Length','0'))); self.do_GET()
    def log_message(self,*args): pass
server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
pathlib.Path(sys.argv[1]).write_text(str(server.server_port))
server.serve_forever()
PY
AER_FIXTURE_PID=$!
cleanup() {
    kill "$AER_FIXTURE_PID" 2>/dev/null || true
    wait "$AER_FIXTURE_PID" 2>/dev/null || true
    rm -f .build/tests/tab-sleep-activity-port
}
trap cleanup EXIT
for ((i=0;i<100;i++)); do
    [[ -s .build/tests/tab-sleep-activity-port ]] && break
    sleep 0.02
done
.build/tests/tab-sleep-activity-tests "$(cat .build/tests/tab-sleep-activity-port)"

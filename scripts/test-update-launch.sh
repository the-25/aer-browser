#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
AER_ROOT="$PWD"
source scripts/toolchain.sh
"$AER_CARGO" build --manifest-path core/Cargo.toml --release --locked
app="$PWD/.build/tests/UpdateLaunchTests.app"
mkdir -p "$app/Contents/MacOS" .build/module-cache
cat > "$app/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.aer.update-launch-tests</string>
<key>CFBundleExecutable</key><string>update-launch</string>
<key>CFBundleShortVersionString</key><string>1.3.2</string>
</dict></plist>
PLIST
xcrun swiftc -j 4 -swift-version 5 -parse-as-library -D AER_BUILD_PREVIEW -D AER_EXTERNAL_LINK_TESTING \
    -module-cache-path .build/module-cache -target arm64-apple-macos14.0 \
    -import-objc-header core/include/aer_core.h Sources/*.swift Tests/TestSupport.swift Tests/UpdateLaunchTests.swift \
    -L core/target/release -laer_core -lsqlite3 -liconv \
    -framework AppKit -framework SwiftUI -framework WebKit -framework Security \
    -o "$app/Contents/MacOS/update-launch"
python3 - "$app/Contents/MacOS/update-launch" <<'PY'
import http.server, json, os, subprocess, sys, threading

requests = []
class Manifest(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        requests.append(self.path)
        if self.path != '/version.json' or version is None:
            self.send_error(503)
            return
        body = json.dumps(dict(version=version, date='2026-12-23', dmgUrl=base+'/test.dmg',
                               size=123, sha256='0'*64, minimumMacOS='14.0', architecture='arm64')).encode()
        self.send_response(200)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

with http.server.HTTPServer(('127.0.0.1', 0), Manifest) as server:
    base = 'http://127.0.0.1:' + str(server.server_port)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    for version in ('1.3.3', '1.3.3', '1.3.2', None):
        requests.clear()
        args = [sys.argv[1]] + (['--newer'] if version == '1.3.3' else [])
        result = subprocess.run(args, env=dict(os.environ, AER_UPDATE_MANIFEST_URL=base+'/version.json'))
        if result.returncode or requests != ['/version.json']:
            sys.exit(f'FAIL: launch with {version}, requests {requests}')
    server.shutdown()
print('PASS: two consecutive launches, current version, server error, no sheet or download')
PY

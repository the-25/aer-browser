"""Isolated loopback generated-document and two-origin sign-in fixtures."""
import http.server
import json
import pathlib
import sys
import threading
from urllib.parse import urlsplit


class Handler(http.server.BaseHTTPRequestHandler):
    app_origin = ""
    provider_origin = ""
    provider_completions = []
    app_callbacks = []
    records_lock = threading.Lock()

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/requests":
            with Handler.records_lock:
                records = {"providerCompletions": list(Handler.provider_completions),
                           "appCallbacks": list(Handler.app_callbacks)}
            return self.respond(json.dumps(records), mime="application/json")
        if path == "/app/opener":
            script = """
                window.authResult = '';
                window.addEventListener('message', event => {
                    if (event.origin === location.origin && event.source === window.authPopup &&
                        event.data && event.data.kind === 'aer-auth-fixture' &&
                        event.data.state === 'state-sentinel' && event.data.code === 'local-fixture-code') {
                        window.authResult = event.data.code;
                        document.title = 'Signed in fixture';
                    }
                });
                const popupBlob = new Blob(['<!doctype html><title>Blob popup preview</title><main id="blob-sentinel">popup-preview-sentinel</main>'], {type: 'text/html'});
                const popupURL = URL.createObjectURL(popupBlob);
                const sameTabBlob = new Blob(['<!doctype html><title>Blob same-tab preview</title><main id="blob-sentinel">same-tab-preview-sentinel</main>'], {type: 'text/html'});
                document.getElementById('blob-same').href = URL.createObjectURL(sameTabBlob);
                document.getElementById('blob-open').onclick = () => { window.blobPopup = window.open(popupURL, 'aerBlobPreview'); };
                document.getElementById('focus-open').onclick = () => { window.focusPopup = window.open('/app/closable', 'aerFocusPopup'); };
                document.getElementById('auth-open').onclick = () => { window.authPopup = window.open(PROVIDER_ORIGIN + '/provider/login?state=state-sentinel', 'aerAuthFixture'); };
            """.replace("PROVIDER_ORIGIN", json.dumps(Handler.provider_origin))
            return self.page("Website popup opener", """
                <button id="focus-open">Open closable popup</button>
                <button id="blob-open">Open generated preview</button>
                <a id="blob-same">Open generated document in this tab</a>
                <button id="auth-open">Sign in with local provider</button>
            """, script, cookie="aer_app_session=app-session-sentinel; Path=/app; HttpOnly; SameSite=Lax")
        if path == "/app/closable":
            return self.page("Closable popup", '<button id="close-popup" onclick="window.close()">Close popup</button>')
        if path == "/provider/login":
            return self.page("Provider sign-in fixture", '<button id="auth-complete" onclick="location.href=\'/provider/complete?state=state-sentinel\'">Complete sign-in</button>',
                             cookie="aer_provider_session=provider-session-sentinel; Path=/provider; HttpOnly; SameSite=Lax")
        if path == "/provider/complete":
            with Handler.records_lock:
                Handler.provider_completions.append({"cookie": self.headers.get("Cookie", "")})
            self.send_response(302)
            self.send_header("Location", Handler.app_origin + "/app/callback?state=state-sentinel&code=local-fixture-code")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if path == "/app/callback":
            with Handler.records_lock:
                Handler.app_callbacks.append({"cookie": self.headers.get("Cookie", "")})
            script = """
                window.opener.postMessage({kind: 'aer-auth-fixture', state: 'state-sentinel', code: 'local-fixture-code'}, APP_ORIGIN);
                window.close();
            """.replace("APP_ORIGIN", json.dumps(Handler.app_origin))
            return self.page("Local sign-in callback", "Local sign-in complete", script)
        self.send_error(404)

    def page(self, title, body, script="", cookie=None):
        html = ('<!doctype html><html><head><meta charset="utf-8"><title>' + title + '</title>'
                '<style>body {margin:24px;font:16px system-ui} button,a {display:block;margin:16px 0;padding:12px;width:340px}</style>'
                '</head><body>' + body + '<script>' + script + '</script></body></html>')
        return self.respond(html, cookie=cookie)

    def respond(self, text, mime="text/html; charset=utf-8", cookie=None):
        content = text.encode()
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(content)))
        if cookie:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()
        try:
            self.wfile.write(content)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *_):
        pass


app = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
provider = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
Handler.app_origin = f"http://127.0.0.1:{app.server_port}"
Handler.provider_origin = f"http://127.0.0.1:{provider.server_port}"
threading.Thread(target=provider.serve_forever, daemon=True).start()
pathlib.Path(sys.argv[1]).write_text(f"{app.server_port} {provider.server_port}\n")
app.serve_forever()

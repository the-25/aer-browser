"""Local fixture to catch aer refresh turning POST responses into GET."""
import base64
import http.server
import io
import math
import wave
import pathlib
import sys
import struct
import zlib
import json
import threading
import time


def png(width, height):
    chunk = lambda kind, data: struct.pack("!I", len(data)) + kind + data + struct.pack("!I", zlib.crc32(kind + data) & 0xffffffff)
    content = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack("!2I5B", width, height, 8, 2, 0, 0, 0))
    return content + chunk(b"IDAT", zlib.compress((b"\x00" + bytes([100, 140, 120]) * width) * height)) + chunk(b"IEND", b"")


def music_page(seconds=60):
    # Quiet mono PCM in the page itself, so seeking never depends on HTTP range support.
    data = io.BytesIO()
    with wave.open(data, "wb") as wav:
        wav.setparams((1, 2, 8000, 0, "NONE", ""))
        cycle = b"".join(struct.pack("<h", int(8 * math.sin(i * math.tau / 40))) for i in range(40))
        wav.writeframes(cycle * 200 * seconds)
    source = base64.b64encode(data.getvalue()).decode()
    return f'''<!doctype html><title>Local audio</title>
        <style>body {{display:grid;place-items:center;height:100vh;margin:0}}
        button {{padding:20px 48px;font:18px system-ui}}</style>
        <audio src="data:audio/wav;base64,{source}" preload="auto"></audio>
        <button onclick="document.querySelector('audio').play()">Play</button>
        <script>
        navigator.mediaSession.metadata = new MediaMetadata({{
            title: 'Polar Light', artist: 'aer.', artwork: [{{src: '/cdn-icon.png', type: 'image/png'}}]
        }});
        </script>'''.encode()


class Handler(http.server.BaseHTTPRequestHandler):
    posts = 0
    ready_loads = 0
    paths = []
    cdn_cookies = []
    cdn_port = 0
    retry_allowed = False
    popup_requests = []

    def do_GET(self):
        Handler.paths.append(self.path)
        if self.path == "/music":
            return self.binary(music_page(), "text/html; charset=utf-8")
        if self.path == "/requests":
            return self.binary(json.dumps({"paths": Handler.paths, "cdnCookies": Handler.cdn_cookies,
                                           "popupRequests": Handler.popup_requests}).encode(), "application/json")
        if self.path.startswith("/retry-control?"):
            Handler.retry_allowed = self.path.endswith("allow=true")
            return self.respond("Retry fixture updated")
        if self.path == "/retry-destination":
            if not Handler.retry_allowed:
                self.connection.close()
                return
            return self.respond("Retry recovered result")
        if self.path == "/popup-form":
            return self.respond("Popup form result", extra_body='<form method="POST" action="/popup-result" target="_blank"><input name="fixture_token" value="post-body-sentinel"><button id="popup-submit">Submit</button></form>')
        if self.path == "/popup-window":
            return self.respond("Popup opener result", extra_body='''<button id="popup-open" onclick="window.aerFixturePopup = window.open('about:blank', 'aerFixturePopup'); if (window.aerFixturePopup) { window.aerFixturePopup.document.write('<title>Written popup result</title><p>Written by the opener</p>'); window.aerFixturePopup.document.close(); }">Open popup</button>''')
        if self.path == "/wake-preview":
            time.sleep(0.45)
            return self.respond("Wake preview result")
        if self.path == "/wake-no-store":
            return self.respond("No store result", no_store=True)
        if self.path == "/same-document":
            return self.respond("Same document result", extra_body='<a href="#first" id="fragment-link">Fragment</a>')
        if self.path == "/zoom-redirect":
            self.send_response(302)
            self.send_header("Location", f"http://localhost:{self.server.server_port}/same-document")
            self.end_headers()
            return
        if self.path == "/popup-result":
            Handler.popup_requests.append({"method": "GET", "body": "", "cookie": self.headers.get("Cookie", ""),
                                           "referer": self.headers.get("Referer", "")})
            return self.respond("Popup GET result")
        if self.path == "/disconnect":
            self.connection.close()
            return
        if self.path == "/redirect-ready":
            self.send_response(302)
            self.send_header("Location", "/slow-document?redirect=1")
            self.end_headers()
            return
        if self.path.startswith("/slow-document"):
            time.sleep(2)
            return self.respond("Slow document result")
        if self.path == "/reload-ready":
            Handler.ready_loads += 1
            return self.respond(f"Ready reload {Handler.ready_loads}", extra_body=f'<img src="/stalled.png?reload={Handler.ready_loads}">')
        if self.path in ("/history-ready", "/history-ready-current"):
            return self.respond("History ready result", extra_body='<script>history.replaceState({}, "", "/history-ready-current")</script><img src="/stalled.png?history=1">')
        if self.path == "/cdn-icon.png":
            Handler.cdn_cookies.append(self.headers.get("Cookie", ""))
            return self.binary(png(24, 24), "image/png")
        if self.path == "/delayed-icon.png":
            time.sleep(0.4)
            return self.binary(png(24, 24), "image/png")
        if self.path == "/cdn-icons":
            return self.respond("CDN icon result", f'<link rel="icon" href="http://127.0.0.1:{Handler.cdn_port}/cdn-icon.png">')
        if self.path == "/early-icons":
            return self.respond("Early icon result", f'<link rel="icon" href="http://127.0.0.1:{Handler.cdn_port}/cdn-icon.png">', '<img src="/stalled.png">')
        if self.path == "/history-icons":
            return self.respond("History icon result", f'<link rel="icon" href="http://127.0.0.1:{Handler.cdn_port}/delayed-icon.png">', '<script>setTimeout(() => history.replaceState({}, "", "/history-current"), 30)</script>')
        if self.path.startswith("/stalled.png"):
            time.sleep(5)
            return self.binary(png(16, 16), "image/png")
        if self.path == "/oversize.png":
            return self.binary(b"0" * (600 * 1024), "image/png")
        if self.path == "/huge.png":
            return self.binary(png(5000, 1), "image/png")
        if self.path == "/redirect-icon.png":
            self.send_response(302)
            self.send_header("Location", f"http://localhost:{self.server.server_port}/foreign-icon.png")
            self.end_headers()
            return
        if self.path == "/bounded-icons":
            return self.respond("Bounded icon result", '<link rel="icon" href="/oversize.png"><link rel="icon" href="/huge.png"><link rel="icon" href="/never-icon.png">')
        if self.path == "/private-icons":
            return self.respond("Private icon result", f'<link rel="icon" href="/redirect-icon.png"><link rel="icon" href="ftp://localhost:{self.server.server_port}/foreign-icon.png">')
        if self.path.startswith("/site-icon.png") or self.path == "/favicon.ico":
            return self.binary(png(16, 16), "image/png")
        if self.path.startswith("/appearance"):
            return self.respond("Appearance result", """<style>
                body { background-color: rgb(245, 245, 245); }
                @media (prefers-color-scheme: dark) {
                    body { background-color: rgb(20, 20, 20); }
                }
            </style><link rel="icon" href="/site-icon.png">""")
        self.respond("GET result")

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path == "/popup-result":
            Handler.popup_requests.append({"method": "POST", "body": body.decode(), "cookie": self.headers.get("Cookie", ""),
                                           "referer": self.headers.get("Referer", "")})
            return self.respond("Popup POST result")
        Handler.posts += 1
        self.respond(f"POST result {Handler.posts}")

    def respond(self, title, extra_head="", extra_body="", no_store=False):
        content = f"<html><head><title>{title}</title>{extra_head}</head><body>{title}{extra_body}</body></html>".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        if no_store:
            self.send_header("Cache-Control", "private, no-store")
        self.send_header("Set-Cookie", "aer_icon_session=private; Path=/; HttpOnly; SameSite=Lax")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        try:
            self.wfile.write(content)
        except (BrokenPipeError, ConnectionResetError):
            pass  # A provisional main-document load can be stopped by the test.

    def binary(self, content, mime):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        try:
            self.wfile.write(content)
        except (BrokenPipeError, ConnectionResetError):
            pass  # The browser deliberately cancels oversized icons.

    def log_message(self, *_):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
cdn = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
Handler.cdn_port = cdn.server_port
threading.Thread(target=cdn.serve_forever, daemon=True).start()
pathlib.Path(sys.argv[1]).write_text(str(server.server_port))
server.serve_forever()

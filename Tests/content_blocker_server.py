#!/usr/bin/env python3
"""Loopback-only content-rule fixture. Never contacts any external host."""
import collections
import http.server
import json
import pathlib
import socket
import subprocess
import sys
import threading
import urllib.parse

records = collections.defaultdict(collections.Counter)
records_lock = threading.Lock()
releases = collections.defaultdict(threading.Event)


class Handler(http.server.BaseHTTPRequestHandler):
    def handle(self):
        try:
            super().handle()
        except ConnectionResetError:
            pass  # WebKit may discard a speculative loopback connection.

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        token = urllib.parse.parse_qs(parsed.query).get("token", [""])[0]
        port = self.server.server_port
        if parsed.path == "/pending":
            with records_lock:
                records[token]["pending"] += 1
                release = releases[token]
            release.wait(timeout=10)
        if parsed.path in ("/abort", "/pending"):
            self.connection.shutdown(socket.SHUT_RDWR)
            self.connection.close()
            return
        if parsed.path == "/redirect":
            port = getattr(self.server, "redirect_port", port)
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{port}/fixture?token={urllib.parse.quote(token, safe='')}")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if parsed.path in ("/requests", "/release"):
            with records_lock:
                if parsed.path == "/release":
                    releases[token].set()
                body = json.dumps({key: records[token][key] for key in ("tracker", "ordinary", "pending")}).encode()
            mime = "application/json"
        elif parsed.path == "/tracker.js":
            with records_lock:
                records[token]["tracker"] += 1
            body = b"window.trackerLoaded = true;"
            mime = "application/javascript"
        elif parsed.path == "/ordinary.js":
            with records_lock:
                records[token]["ordinary"] += 1
            body = b"window.ordinaryLoaded = true;"
            mime = "application/javascript"
        elif parsed.path == "/fixture":
            encoded_token = urllib.parse.quote(token, safe="")
            body = f"""<!doctype html><html><head><title>Content blocker fixture</title>
              <script src="/ordinary.js?token={encoded_token}"></script>
              <script src="http://localhost:{port}/tracker.js?token={encoded_token}"></script>
              </head><body>
              <div id="ad" class="ad-slot">Advertising fixture</div>
              <article id="article">Ordinary article content</article>
              <div id="ordinary-ad-word" class="read-slot">A class-name substring is ordinary content</div>
              <script>window.onload = () => {{ window.fixtureComplete = true; }};</script>
              </body></html>""".encode()
            mime = "text/html; charset=utf-8"
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *_):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
if sys.argv[1] == "--peek":
    peer = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    for source, target in [(server, peer), (peer, server)]:
        source.redirect_port = target.server_port
        threading.Thread(target=source.serve_forever, daemon=True).start()
    sys.exit(subprocess.run([sys.argv[2], str(server.server_port), str(peer.server_port)], timeout=120).returncode)
else:
    pathlib.Path(sys.argv[1]).write_text(str(server.server_port))
    server.serve_forever()

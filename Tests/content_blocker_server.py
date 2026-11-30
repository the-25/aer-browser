#!/usr/bin/env python3
"""Loopback-only content-rule fixture. Never contacts any external host."""
import collections
import http.server
import json
import pathlib
import socket
import sys
import threading
import urllib.parse

records = collections.defaultdict(collections.Counter)
records_lock = threading.Lock()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        token = urllib.parse.parse_qs(parsed.query).get("token", [""])[0]
        port = self.server.server_port
        if parsed.path == "/abort":
            self.connection.shutdown(socket.SHUT_RDWR)
            self.connection.close()
            return
        if parsed.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", f"http://127.0.0.1:{port}/fixture?token={urllib.parse.quote(token, safe='')}")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if parsed.path == "/requests":
            with records_lock:
                body = json.dumps({"tracker": records[token]["tracker"], "ordinary": records[token]["ordinary"]}).encode()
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
pathlib.Path(sys.argv[1]).write_text(str(server.server_port))
server.serve_forever()

#!/usr/bin/env python3
"""Loopback-only password fixtures. No credentials are written to disk."""
import http.server
import pathlib
import sys
import urllib.parse


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_args):
        pass

    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.respond("<title>password-done</title><p>Submitted</p>")

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == "/done":
            self.respond("<title>password-done</title><p>Submitted</p>")
            return
        password_attributes = 'autocomplete="current-password"'
        extra = ""
        username = '<input id="username" name="username" autocomplete="username">'
        if path == "/new-password":
            password_attributes = 'autocomplete="new-password"'
        elif path == "/multiple":
            extra = '<input type="password" autocomplete="new-password" name="confirm">'
        elif path == "/hidden":
            password_attributes += ' style="display:none"'
        elif path == "/readonly":
            password_attributes += " readonly"
        elif path == "/ambiguous":
            username = '<input id="username" name="first"><input name="second">'
        elif path == "/unannotated":
            password_attributes = ""
        action = "/done"
        if path == "/cross-origin":
            action = f"http://localhost:{self.server.server_port}/done"
        frame = ""
        if path == "/iframe":
            frame = f'<iframe id="child" src="http://localhost:{self.server.server_port}/standard"></iframe><iframe id="same-child" src="/standard"></iframe>'
        script = "window.submissions = 0;"
        if path != "/navigate":
            script += "document.getElementById('login').addEventListener('submit', event => { event.preventDefault(); window.submissions++; });"
        self.respond(f'''<!doctype html><title>password-{path[1:]}</title>
            <style>body{{padding:30px}}input,button{{display:block;margin:12px;padding:8px}}</style>
            <form id="login" method="post" action="{action}">
              {username}<input id="password" name="password" type="password" {password_attributes}>
              {extra}<button id="submit" type="submit">Sign in</button>
              <button id="unrelated" type="button">Other action</button>
            </form>{frame}<script>{script}</script>''')

    def respond(self, content):
        data = content.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
pathlib.Path(sys.argv[1]).write_text(str(server.server_port), encoding="utf-8")
server.serve_forever()

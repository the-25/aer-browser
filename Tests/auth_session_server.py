#!/usr/bin/env python3
"""Loopback-only synthetic authentication; never contacts real accounts."""
import http.server
import json
import pathlib
import sys

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *args):
        pass
    def do_GET(self):
        path = self.path.split('?', 1)[0]
        if path == '/favicon.ico':
            self.send_error(404)
            return
        incoming = self.headers.get('Cookie', '')
        signed_in = 'aer_auth_durable=durable-fixture' in incoming
        title = 'Auth seeded' if path == '/login' else ('Signed in' if signed_in else 'Signed out')
        if path == '/blank':
            title = 'Idle page'
        script = ''
        if path == '/login':
            script = "localStorage.setItem('aer-auth-local', 'local-fixture'); sessionStorage.setItem('aer-auth-tab', 'tab-fixture');"
        if path == '/logout':
            title = 'Signed out'
            script = "localStorage.removeItem('aer-auth-local'); sessionStorage.removeItem('aer-auth-tab');"
        payload = ('<!doctype html><title>' + title + '</title><body>' + title +
                   '<script>window.authRequest = ' + json.dumps({'durable': signed_in,
                      'session': 'aer_auth_session=session-fixture' in incoming,
                      'restricted': 'aer_auth_restricted=' in incoming}) + ';' + script + '</script></body>').encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Cache-Control', 'no-store')
        if path == '/login':
            self.send_header('Set-Cookie', 'aer_auth_durable=durable-fixture; Max-Age=3600; Path=/; HttpOnly; SameSite=Lax')
            self.send_header('Set-Cookie', 'aer_auth_session=session-fixture; Path=/; HttpOnly; SameSite=Lax')
            self.send_header('Set-Cookie', 'aer_auth_restricted=restricted-fixture; Max-Age=3600; Path=/restricted/; HttpOnly; SameSite=Lax')
        if path == '/logout':
            self.send_header('Set-Cookie', 'aer_auth_durable=; Max-Age=0; Path=/; HttpOnly; SameSite=Lax')
            self.send_header('Set-Cookie', 'aer_auth_session=; Max-Age=0; Path=/; HttpOnly; SameSite=Lax')
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
pathlib.Path(sys.argv[1]).write_text(str(server.server_address[1]))
server.serve_forever()

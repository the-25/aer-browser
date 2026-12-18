#!/usr/bin/env python3
"""Loopback-only real document/icon fetches and deterministic request counts."""
import http.server
import json
import pathlib
import struct
import sys
import threading
import time
import zlib


def png(color):
    def chunk(kind, data):
        return (struct.pack('!I', len(data)) + kind + data +
                struct.pack('!I', zlib.crc32(kind + data) & 0xffffffff))
    return (b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('!2I5B', 64, 64, 8, 2, 0, 0, 0)) +
            chunk(b'IDAT', zlib.compress((b'\x00' + bytes(color) * 64) * 64)) + chunk(b'IEND', b''))


class Handler(http.server.BaseHTTPRequestHandler):
    paths = {}
    lock = threading.Lock()

    def do_GET(self):
        if self.path == '/requests':
            with self.lock:
                content = json.dumps({'paths': self.paths}).encode()
            return self.respond(content, 'application/json')
        with self.lock:
            self.paths[self.path] = self.paths.get(self.path, 0) + 1
        path = self.path.split('?', 1)[0]
        if path in ('/motion/C', '/motion/P'):
            title = 'Pin P' if path.endswith('/P') else 'Page C'
            doc = f'<!doctype html><title>{title}</title><link rel="icon" href="/motion/marker.png"><body>Motion fixture</body>'
            return self.respond(doc.encode(), 'text/html; charset=utf-8')
        if path == '/motion/marker.png':
            return self.respond(png((255, 0, 255)), 'image/png')
        if path == '/favicon.ico':
            self.send_error(404)
            return
        if path.endswith('.png'):
            if path == '/late.png':
                time.sleep(1.5)
            return self.respond(png((210, 60, 40) if path == '/pinned.png' else (40, 80, 200)), 'image/png')
        name = path.strip('/')
        icon = '' if name == 'keeper' else '<link rel="icon" href="/' + name + '.png">'
        content = ('<!doctype html><title>Icon ' + name + '</title>' + icon + '<body>Local icon fixture</body>').encode()
        self.respond(content, 'text/html; charset=utf-8')

    def respond(self, content, mime):
        self.send_response(200)
        self.send_header('Content-Type', mime)
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', str(len(content)))
        self.end_headers()
        try:
            self.wfile.write(content)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *_):
        pass


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
pathlib.Path(sys.argv[1]).write_text(str(server.server_port))
server.serve_forever()

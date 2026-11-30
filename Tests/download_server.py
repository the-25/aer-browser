#!/usr/bin/env python3
"""Local HTTP fixtures for real WebKit download integration checks."""
import base64
import http.server
import pathlib
import socket
import sys
import time

PAYLOAD = b"aer download fixture\x00\xff\n" * 4096
IMAGE = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aS9sAAAAASUVORK5CYII=")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path == "/context-source":
            body = b'''<!doctype html><title>Context downloads</title><body style="margin:0">
              <img id="picture" src="/context-image.png" style="position:absolute;left:30px;top:30px;width:180px;height:180px">
              <a id="file" href="/plain" style="position:absolute;left:30px;top:250px;font-size:24px">Download file</a>
              </body>'''
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Set-Cookie", "download-auth=present; Path=/")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/context-image.png":
            if "download-auth=present" not in self.headers.get("Cookie", ""):
                self.send_error(403)
                return
            self.send_response(200)
            self.send_header("Content-Type", "image/png")
            self.send_header("Content-Length", str(len(IMAGE)))
            self.end_headers()
            self.wfile.write(IMAGE)
            return
        if path in ("/", "/iframe-source"):
            body = b'''<!doctype html><title>Download source</title><body>Download source
              <a id="attachment" href="/attachment">Attachment</a>
              <a id="attribute" download="attribute.bin" href="/plain">Attribute</a>
              <form method="POST" action="/post"><input name="token" value="keep-post"><button id="post">Download POST</button></form>
              <script>function blobDownload() { const a=document.createElement('a'); a.download='blob.txt'; a.href=URL.createObjectURL(new Blob(['blob contents'], {type:'text/plain'})); document.body.append(a); a.click(); }</script>
              </body>'''
            if path == "/iframe-source":
                body = body.replace(b"<body>", b'<body><iframe src="/attachment"></iframe>')
            self.send_response(200)
            self.send_header("Content-Type", "text/html")
            self.send_header("Set-Cookie", "download-auth=present; Path=/")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if path == "/favicon.ico":
            self.send_error(404)
            return
        if path == "/cookie" and "download-auth=present" not in self.headers.get("Cookie", ""):
            self.send_error(403)
            return
        if path not in ("/attachment", "/unsupported", "/plain", "/slow", "/broken", "/cookie", "/oversized"):
            self.send_error(404)
            return
        self.send_response(200)
        content_type = "application/x-aer-fixture" if path == "/unsupported" else ("text/plain" if path in ("/plain", "/attachment") else "application/octet-stream")
        self.send_header("Content-Type", content_type)
        if path != "/unsupported" and path != "/plain":
            self.send_header("Content-Disposition", 'attachment; filename="fixture.bin"')
        self.send_header("Content-Length", str(300 * 1024 * 1024 if path == "/oversized" else len(PAYLOAD)))
        self.end_headers()
        try:
            if path == "/oversized":
                return
            elif path == "/broken":
                self.wfile.write(PAYLOAD[:1024])
                self.wfile.flush()
                self.connection.shutdown(socket.SHUT_RDWR)
                self.connection.close()
            elif path == "/slow":
                for offset in range(0, len(PAYLOAD), 1024):
                    self.wfile.write(PAYLOAD[offset:offset + 1024])
                    self.wfile.flush()
                    time.sleep(0.025)
            else:
                self.wfile.write(PAYLOAD)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        if self.path != "/post" or body != b"token=keep-post":
            self.send_error(400)
            return
        payload = b"POST body preserved"
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Disposition", 'attachment; filename="post.bin"')
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
pathlib.Path(sys.argv[1]).write_text(str(server.server_address[1]))
server.serve_forever()

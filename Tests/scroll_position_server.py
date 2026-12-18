"""Owned loopback documents with predictable horizontal and vertical scrolling."""
import http.server
import pathlib
import sys
import time


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith('/hold'):
            time.sleep(0.8)
        replacement = """<script>
            if (!sessionStorage.getItem('replaced')) {
                sessionStorage.setItem('replaced','yes');
                document.write('<img src=/hold>');
                setTimeout(() => location.reload(), 40);
            } else { window.replacedReady = true; }
        </script>""" if self.path.split('?', 1)[0] == '/replace' else ''
        dark = ("<style>body,main{background:#141414;color:white}</style>"
                if self.path.split('?', 1)[0] == '/dark' else '')
        body = ("<!doctype html><meta charset=utf-8><title>Scroll fixture</title>"
                "<style>html{scroll-behavior:auto}body{margin:0}main{width:2400px;height:9000px;background:linear-gradient(#fff,#bbc)}"
                "input{position:absolute;top:30px}</style>" + dark
                + "<input id=draft value=untouched><main>Scroll fixture</main>" + replacement).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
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

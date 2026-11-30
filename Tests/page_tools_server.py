"""Disposable HTTP documents for native page tools verification."""
import http.server
import pathlib
import sys

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        second = self.path.startswith('/second')
        title = 'Second page tools' if second else 'Page tools fixture'
        text = 'SecondTarget unique sentence.' if second else 'Alpha first. alpha second. ALPHA last. Привет, мир!'
        body = (f'<!doctype html><html><head><meta charset="utf-8"><title>{title}</title>'
                '<style>body{font:18px system-ui;padding:40px}p{margin:28px 0}.print-only{display:none}'
                '@media print{.print-only{display:block}input{display:none}}</style></head>'
                f'<body><h1>{title}</h1><input id="draft" value="untouched"><p>{text}</p>'
                '<p class="print-only">Print stylesheet sentinel</p></body></html>').encode()
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        try:
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass
    def log_message(self, *_):
        pass

server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
pathlib.Path(sys.argv[1]).write_text(str(server.server_port))
server.serve_forever()

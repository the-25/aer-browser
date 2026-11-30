"""Loopback-only fixture for aer's native DOM fullscreen integration test."""
import http.server
import pathlib
import sys


PAGE = b"""<!doctype html><html><head><meta charset="utf-8"><title>aer fullscreen fixture</title>
<style>body{margin:0;background:#eee;font:16px system-ui}button,a{display:inline-block;padding:18px;margin:24px;background:white;color:black}#player{background:#222;color:white;width:480px;height:260px;display:grid;place-items:center}#player:fullscreen{width:100%;height:100%;background:#111}video{width:80%;height:70%}</style></head>
<body><button id="enter">Fullscreen video</button><a id="popup" target="_blank" href="/fixture">Open related tab</a>
<div id="player">Fullscreen player</div>
<script>window.fixtureToken=Math.random().toString(36);window.fullscreenError='';
document.getElementById('enter').onclick=()=>document.getElementById('player').requestFullscreen().catch(error=>window.fullscreenError=error.name+': '+error.message);
document.getElementById('popup').onclick=()=>window.popupClickCount=(window.popupClickCount||0)+1;
</script></body></html>"""


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/fixture":
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(PAGE)))
            self.end_headers()
            self.wfile.write(PAGE)
        else:
            self.send_error(404)

    def log_message(self, *_):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
pathlib.Path(sys.argv[1]).write_text(str(server.server_address[1]))
server.serve_forever()

"""Air-gapped HTTP fixture. Return an in-memory 1 px image for each allowed
test request. Never resolve or forward a destination, even for CONNECT.
"""
import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from urllib.parse import urlsplit

PIXEL = base64.b64decode("R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw==")
HOSTS = {"probe.ads.twitter.com", "ads.twitter.com", "ads.twitter.com.invalid", "assets.aer-test.invalid",
         "ads.samsung.com", "probe.ads.samsung.com", "ads.samsung.com.invalid"}

class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_CONNECT(self):
        if self.path not in {h + ":80" for h in HOSTS}:
            return self.send_error(403)
        self.send_response_only(200)
        self.end_headers()
        self.close_connection = False

    def do_GET(self):
        request = urlsplit(self.path)
        if self.headers.get("Host", "").split(":")[0] not in HOSTS or request.path != "/ad.gif":
            return self.send_error(403)
        if not request.query.isalpha() or len(request.query) > 40:
            return self.send_error(400)
        with self.server.received.open("a") as out:
            print(request.query, file=out)
        self.send_response(200)
        self.send_header("Content-Type", "image/gif")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(PIXEL)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(PIXEL)
        self.close_connection = True

if __name__ == "__main__":
    worker = sys.argv[3:] == ["--only-worker"]
    compiler = sys.argv[3:] == ["--image-compiler"]
    basic = sys.argv[3:] == ["--basic"]
    if basic:
        HOSTS = {"ads.sportradar.com", "assets.aer-fixture.invalid"}
    if compiler:
        HOSTS = {"banners.example.org", "sub.banners.example.org", "near.banners.example.org.invalid",
                 "probe.ads.twitter.com"}
    if worker:
        HOSTS = {"ads.aer-fixture.invalid", "assets.aer-fixture.invalid"}
    with tempfile.TemporaryDirectory() as path, ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        server.received = Path(path) / "received"
        server.received.touch()
        threading.Thread(target=server.serve_forever, daemon=True).start()
        packages = ["ddkjiahejlhfcafbddmgiahcphecmpfh", "gighmmpiobklfepjocnamgkkbiglidom", "cfhdojbkjhnklbpkdaibdccddilifddb"]
        if worker or compiler or basic:
            packages = packages[:1]
        present = [i for i in packages if (Path(sys.argv[2]) / (i + ".crx")).is_file()]
        if not present:
            sys.exit("Supply at least one official uBO Lite, AdBlock, or Adblock Plus package")
        for identifier in present:
            server.received.write_text("")
            print("Testing signed package:", identifier, flush=True)
            subprocess.run([sys.argv[1], sys.argv[2], str(server.server_port), str(server.received), identifier],
                           timeout=210 if compiler or basic else 120, check=True)
        server.shutdown()

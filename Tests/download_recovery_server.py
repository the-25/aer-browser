import http.server, json, pathlib, socket, sys, time
from urllib.parse import parse_qs, urlsplit

ROOT = pathlib.Path(sys.argv[1])
PAYLOAD = bytes(range(256)) * 32768
LIFECYCLE_FILENAMES = {
    "regular-complete": "completed.bin",
    "private-complete": "completed.bin",
    "private-close": "close-incomplete.bin",
    "regular-quit": "quit-paused.bin",
    "private-quit": "quit-incomplete.bin",
}
class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version='HTTP/1.1'
    def log_message(self,*args): pass
    def do_GET(self):
        target = urlsplit(self.path)
        path = target.path
        if path == '/fixture-page':
            page = b'<!doctype html><title>aer download fixture</title>'
            self.send_response(200)
            self.send_header('Content-Type', 'text/html')
            self.send_header('Content-Length', str(len(page)))
            self.end_headers()
            self.wfile.write(page)
            return
        if path == '/favicon.ico':
            self.send_error(404)
            return
        case = parse_qs(target.query).get("case", [""])[0]
        filename = LIFECYCLE_FILENAMES.get(case, "server-suggested.bin")
        incoming=self.headers.get('Range')
        start=int(incoming.split('=')[1].split('-')[0]) if incoming and path != '/ignore-range' else 0
        with (ROOT/'requests.jsonl').open('a') as log: log.write(json.dumps({'path':self.path,'range':incoming,'ifRange':self.headers.get('If-Range'),'start':start})+'\n')
        self.send_response(206 if start else 200)
        self.send_header('Content-Type','application/octet-stream')
        self.send_header('Content-Disposition', f'attachment; filename="{filename}"')
        self.send_header('Content-Length',str(len(PAYLOAD)-start))
        if path != '/no-validators':
            self.send_header('Accept-Ranges','bytes')
            self.send_header('ETag','"aer-resume-v1"')
            self.send_header('Last-Modified','Wed, 21 Oct 2015 07:28:00 GMT')
        if start: self.send_header('Content-Range',f'bytes {start}-{len(PAYLOAD)-1}/{len(PAYLOAD)}')
        self.end_headers()
        try:
            limit = start + 131072 if path == '/broken' and not start else len(PAYLOAD)
            for offset in range(start, min(limit,len(PAYLOAD)),16384):
                self.wfile.write(PAYLOAD[offset:offset+16384]); self.wfile.flush(); time.sleep(0.03 if path == '/slow' else 0.004)
            if path == '/broken' and not start:
                self.connection.shutdown(socket.SHUT_RDWR); self.connection.close()
        except (BrokenPipeError, ConnectionResetError, OSError): pass
server=http.server.ThreadingHTTPServer(('127.0.0.1',0),Handler)
(ROOT/'port').write_text(str(server.server_address[1]))
server.serve_forever()

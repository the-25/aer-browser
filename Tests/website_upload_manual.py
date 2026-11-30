"""Loopback upload fixture: python3 website_upload_manual.py DIRECTORY [PORT_FILE]."""
import http.server
import json
import pathlib
import sys


HTML = b'''<!doctype html><title>Aer upload fixture ready</title>
<style>body{font:18px system-ui;max-width:850px;margin:35px}label{display:block;margin:25px 0}input{display:block;margin-top:8px}pre{white-space:pre-wrap}</style>
<h1>Aer local upload fixture</h1>
<p>Choose the generated files using the native picker. Each change reads file contents and posts the result to this loopback server.</p>
<label>Single attachment<input id="single" type="file" onchange="upload(this)"></label>
<label>Multiple attachments<input id="multiple" type="file" multiple onchange="upload(this)"></label>
<label>Directory attachment<input id="directory" type="file" webkitdirectory onchange="upload(this)"></label>
<pre id="status">Waiting for a selection</pre>
<script>
window.results={};
async function upload(input) {
  document.title='Aer '+input.id+' reading';
  try {
    const files=await Promise.all(Array.from(input.files,async file=>({
      name:file.name,relativePath:file.webkitRelativePath,content:await file.text()
    })));
    files.sort((a,b)=>(a.relativePath||a.name).localeCompare(b.relativePath||b.name));
    const response=await fetch('/upload',{method:'POST',headers:{'Content-Type':'application/json'},
      body:JSON.stringify({kind:input.id,files})});
    if(!response.ok) throw new Error('HTTP '+response.status);
    const result=await response.json();
    results[input.id]=result;
    document.getElementById('status').textContent=JSON.stringify(results,null,2);
    document.title='Aer '+input.id+' uploaded '+result.files.length;
  } catch(error) {
    document.getElementById('status').textContent=String(error);
    document.title='Aer upload failed';
  }
}
</script>'''


class Handler(http.server.BaseHTTPRequestHandler):
    uploads = []
    output_directory = None

    def reply(self, content, content_type="application/json", status=200):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(content)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(content)

    def do_GET(self):
        if self.path in ("/", "/fixture"):
            return self.reply(HTML, "text/html; charset=utf-8")
        if self.path == "/replacement":
            return self.reply(b"<!doctype html><title>Aer replacement fixture</title><p>Replacement navigation completed.</p>",
                              "text/html; charset=utf-8")
        if self.path == "/uploads":
            return self.reply(json.dumps(self.uploads).encode())
        self.reply(b'{}', status=404)

    def do_POST(self):
        if self.path != "/upload":
            return self.reply(b'{}', status=404)
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= 1_048_576:
                raise ValueError("Fixture upload must be at most 1 MiB")
            payload = json.loads(self.rfile.read(length))
            if payload.get("kind") not in ("single", "multiple", "directory") or not isinstance(payload.get("files"), list):
                raise ValueError("Expected an attachment kind and files")
            files = [{key: file[key] for key in ("name", "relativePath", "content")} for file in payload["files"]]
            if not all(isinstance(value, str) for file in files for value in file.values()):
                raise ValueError("Expected text fixture files")
            result = {"kind": payload["kind"], "files": files}
        except (ValueError, TypeError, KeyError) as error:
            return self.reply(json.dumps({"error": str(error)}).encode(), status=400)
        self.uploads.append(result)
        (self.output_directory / "uploads.json").write_text(json.dumps(self.uploads, indent=2))
        self.reply(json.dumps(result).encode())


def main():
    if not 2 <= len(sys.argv) <= 3:
        raise SystemExit("Usage: website_upload_manual.py DIRECTORY [PORT_FILE]")
    directory = pathlib.Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, exist_ok=True)
    files = {
        "single/one.txt": "single attachment",
        "multiple/first.txt": "first attachment",
        "multiple/second.txt": "second attachment",
        "directory/root.txt": "directory root",
        "directory/nested/child.txt": "directory nested",
    }
    for name, content in files.items():
        path = directory / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
    Handler.output_directory = directory
    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    base = f"http://127.0.0.1:{server.server_port}"
    (directory / "url.txt").write_text(base + "/")
    (directory / "uploads.json").write_text("[]")
    if len(sys.argv) == 3:
        pathlib.Path(sys.argv[2]).write_text(str(server.server_port))
    print(json.dumps({"url": base + "/", "directory": str(directory), "files": files}), flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()

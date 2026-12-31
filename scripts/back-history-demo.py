"""Serve five intentionally snapshot-safe pages, only on the local computer."""

import argparse
import html
import http.server

PREFIX = "/aer-preview/history/"
PAGES = (
    ("Field Notes", "TRAIL REPORT 01", "A quiet route through the peaks.", "#e7c86a", "#887123", "△"),
    ("Studio Radio", "ON AIR / 02", "A late-night set for one more hour.", "#303b71", "#d3cdfa", "◎"),
    ("Grove Market", "WEEKEND INDEX 03", "A little market under orange skies.", "#ed835b", "#852c32", "◒"),
    ("Type Archive", "SPECIMEN 04", "Letterforms worth a second look.", "#aacba5", "#395b43", "Aa"),
    ("The Current Page", "NOW READING 05", "What did you have open a moment ago?", "#eeeff4", "#535378", "↶"),
)


def history_document(path):
    if not path.startswith(PREFIX) or path.removeprefix(PREFIX) not in ("1", "2", "3", "4", "5"):
        return None
    index = int(path.removeprefix(PREFIX)) - 1
    title, eyebrow, tagline, background, accent, mark = PAGES[index]
    next_link = (
        f'<a href="{PREFIX}{index + 2}">Next: {html.escape(PAGES[index + 1][0])} →</a>'
        if index < len(PAGES) - 1
        else '<p class="instruction">Press and drag the browser’s Back arrow down.</p>'
    )
    return f"""<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light">
<title>{html.escape(title)}</title>
<link rel="icon" href="data:,">
<style>
    * {{ box-sizing: border-box }}
    html,body {{ margin: 0; min-height: 100%; background: {background}; color: {accent}; font: 16px system-ui, sans-serif }}
    main {{ position: relative; margin: 0 auto; max-width: 1040px; padding: 7vh 8vw 9vh; min-height: 74vh; overflow: hidden }}
    .eyebrow {{ font: 700 12px ui-monospace, monospace; letter-spacing: .18em; padding-bottom: 16px }}
    h1 {{ position: relative; z-index: 1; margin: 0; max-width: 7em; color: {accent}; font: 750 clamp(48px, 9vw, 120px)/.96 system-ui,sans-serif; letter-spacing: -.075em }}
    .tagline {{ font-size: clamp(14px, 2.1vw, 20px); margin: 18px 0 28px }}
    .mark {{ position: absolute; z-index: 0; right: 8%; top: 10%; font: 700 clamp(120px, 35vw, 390px)/1 Georgia,serif; opacity: .19; pointer-events: none }}
    a {{ display: inline-block; position: relative; font-weight: 650; color: inherit; text-decoration: none; border: 1px solid; border-radius: 30px; padding: 12px 16px }}
    a:hover {{ background: #ffffff40 }}
    .instruction {{ display: inline-block; font-weight: 650; border-radius: 24px; padding: 12px 16px; background: #ffffffa0 }}
</style>
<main><div class="eyebrow">{eyebrow}</div><h1>{title}</h1>
<div class="mark" aria-hidden="true">{mark}</div><p class="tagline">{tagline}</p>{next_link}</main>
</html>""".encode("utf-8")


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = history_document(self.path)
        if body is None:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("X-Aer-History-Demo", "snapshot")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()
    server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print(f"http://127.0.0.1:{server.server_port}{PREFIX}1", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()

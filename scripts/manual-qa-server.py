#!/usr/bin/env python3
"""Optional localhost manual-QA surface. No uploads, accounts, or disk state."""
import argparse
import base64
import http.cookies
import http.server
from pathlib import Path
import re
import struct
import subprocess
import sys
import time
from urllib.parse import urlsplit
import zlib

INDEX = Path(__file__).resolve().parents[1] / "docs/qa/fixtures/index.html"
SIZE, CHUNK, ETAG = 16 * 1024 * 1024, 128 * 1024, '"aer-manual-qa-v1"'
BLOCK = bytes(range(256)) * (CHUNK // 256)


def png():
    def part(kind, data):
        return struct.pack("!I", len(data)) + kind + data + struct.pack("!I", zlib.crc32(kind + data))
    pixels = b"".join(b"\0" + bytes([30 + y * 2, 120, 210]) * 96 for y in range(64))
    return b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack("!2I5B", 96, 64, 8, 2, 0, 0, 0)) + part(b"IDAT", zlib.compress(pixels)) + part(b"IEND", b"")


PNG = png()
POPUP = """<!doctype html><meta charset=utf-8><title>aer: тестовое окно</title>
<h1>Новая страница открылась</h1><p>Теперь нажми кнопку ниже. Ты должен вернуться к странице с проверками.</p>
<button id=close-popup onclick="window.close()">Закрыть это окно</button>
<p>Если кнопка не сработала, закрой эту вкладку крестиком и сообщи мне об этом.</p>
<a href=/#popups>Вернуться к тестовой странице</a>""".encode()
CLEAN = """<!doctype html><html lang=ru><meta charset=utf-8><title>aer: простая страница для сна</title>
<style>body{font:20px/1.6 system-ui;max-width:760px;margin:40px auto;padding:20px}section{min-height:1200px}</style>
<h1>Проверяем сон вкладки</h1><p>Когда вкладкой долго не пользуются, aer может выгрузить её, чтобы освободить память. Потом он должен открыть её на том же месте.</p>
<section id=top><a href=#bottom>Прокрутить вниз</a><p>Переключись на другую вкладку и не возвращайся сюда 18–20 минут. Затем наведи на эту вкладку: в карточке должно быть «Выгружена». После этого открой её и проверь, что ты остался в том же месте страницы.</p></section>
<section id=bottom><h2>Нижняя часть</h2><p>Запомни это место. После возвращения вкладка должна показать его снова.</p><a href=#top>Наверх</a> · <a href=/>К остальным проверкам</a></section></html>""".encode()


class Handler(http.server.BaseHTTPRequestHandler):
    def do_HEAD(self):
        self.respond(head=True)

    def do_GET(self):
        self.respond(head=False)

    def body(self, data, kind="text/html; charset=utf-8", status=200, head=False, headers=None):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        if not head:
            self.wfile.write(data)

    def respond(self, head):
        path = urlsplit(self.path).path
        try:
            if path in ("/", "/index.html"):
                page = INDEX.read_bytes().replace(b"{{PNG_BASE64}}", base64.b64encode(PNG))
                self.body(page, head=head)
            elif path == "/popup":
                self.body(POPUP, head=head)
            elif path == "/clean":
                self.body(CLEAN, head=head)
            elif path in ("/login", "/logout"):
                cookie = "aer_qa_session=demo; Max-Age=604800" if path == "/login" else "aer_qa_session=; Max-Age=0"
                self.body(b"", status=303, head=head, headers={"Location": "/#auth", "Set-Cookie": cookie + "; Path=/; HttpOnly; SameSite=Lax"})
            elif path == "/account":
                cookie = http.cookies.SimpleCookie()
                cookie.load(self.headers.get("Cookie", ""))
                signed_in = cookie.get("aer_qa_session") is not None and cookie["aer_qa_session"].value == "demo"
                text = "Ты вошёл. Браузер запомнил вход на этой тестовой странице." if signed_in else "Сейчас ты не вошёл. Нажми «Войти», чтобы начать проверку."
                self.body(text.encode(), "text/plain; charset=utf-8", head=head)
            elif path == "/image.png":
                self.body(PNG, "image/png", head=head)
            elif path == "/small.txt":
                self.body("Тестовый файл aer. Только локальные данные.\n".encode(), "text/plain; charset=utf-8", head=head, headers={"Content-Disposition": 'attachment; filename="aer-small.txt"'})
            elif path == "/slow.bin":
                self.download(head)
            elif path == "/error":
                self.body("<meta charset=utf-8><h1>Тестовая ошибка сайта</h1><p>Здесь всё по плану: мы специально показали ошибку. Теперь вернись кнопкой «Назад» в aer.</p><a href=/#errors>К проверкам</a>".encode(), status=500, head=head)
            else:
                self.body(b"Not found", "text/plain", status=404, head=head)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, TimeoutError):
            pass  # Pausing/cancelling a download may close its connection.

    def download(self, head):
        start, end, status = 0, SIZE - 1, 200
        byte_range = self.headers.get("Range")
        if byte_range and self.headers.get("If-Range", ETAG) == ETAG:
            match = re.fullmatch(r"bytes=(\d*)-(\d*)", byte_range)
            if match and any(match.groups()):
                first, last = match.groups()
                start, end = (int(first), min(int(last) if last else SIZE - 1, SIZE - 1)) if first else (max(0, SIZE - int(last)), SIZE - 1)
            if not match or not any(match.groups()) or start > end or start >= SIZE:
                self.body(b"Invalid range", "text/plain", status=416, head=head, headers={"Content-Range": f"bytes */{SIZE}"})
                return
            status = 206
        self.send_response(status)
        for key, value in {"Content-Type": "application/octet-stream", "Content-Length": str(end - start + 1), "Content-Disposition": 'attachment; filename="aer-slow-16MiB.bin"', "Accept-Ranges": "bytes", "ETag": ETAG, "Cache-Control": "no-store"}.items():
            self.send_header(key, value)
        if status == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{SIZE}")
        self.end_headers()
        if not head:
            remaining = end - start + 1
            while remaining:
                count = min(CHUNK, remaining)
                # Pattern aligns with absolute offsets, so resumed bytes match.
                shift = start % 256
                self.wfile.write((BLOCK + BLOCK[:256])[shift:shift + count])
                self.wfile.flush()
                remaining -= count
                start += count
                time.sleep(count / (512 * 1024))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--no-open", action="store_true", help="print URL without opening aer")
    parser.add_argument("--port", type=int, default=0, help="reuse a port for interrupted-download tests; default: free random port")
    args = parser.parse_args()
    if not 0 <= args.port <= 65535:
        parser.error("--port must be between 0 and 65535")
    try:
        server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    except OSError as error:
        print(f"Не удалось запустить локальный сервер: {error}", file=sys.stderr)
        return 1
    server.daemon_threads = True
    url = f"http://127.0.0.1:{server.server_port}/"
    print(f"\nСтраница для проверки aer\n{url}\nОставь это окно Terminal открытым, пока проверяешь браузер.\nКогда закончишь, нажми здесь Control+C.\nФайлы, видео и звук никуда не отправляются.\n", flush=True)
    if not args.no_open:
        try:
            app = Path.home() / "Desktop" / "aer.app"
            subprocess.run(["/usr/bin/open", "-a", str(app), url], check=True)
        except (OSError, subprocess.CalledProcessError) as error:
            print(f"Не удалось открыть aer: {error}\nОткройте адрес выше вручную.", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nСервер остановлен.")
    finally:
        server.server_close()


if __name__ == "__main__":
    sys.exit(main())

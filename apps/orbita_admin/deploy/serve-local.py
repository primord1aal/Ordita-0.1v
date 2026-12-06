"""Loopback-only launcher for the existing static Orbita admin app."""

import argparse
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import re
import webbrowser

HOST = "127.0.0.1"
PROJECT = "https://fjqghohhohgvwlmefdmo.supabase.co"
ROOT = Path(__file__).resolve().parents[1] / "dist"
FILES = {
    "/": ("index.html", "text/html"),
    "/index.html": ("index.html", "text/html"),
    "/api.mjs": ("api.mjs", "text/javascript"),
    "/app.mjs": ("app.mjs", "text/javascript"),
    "/styles.css": ("styles.css", "text/css"),
}
CSP = (
    "default-src 'none'; script-src 'self'; style-src 'self'; "
    f"connect-src 'self' {PROJECT}; "
    "base-uri 'none'; form-action 'none'; object-src 'none'; frame-ancestors 'none'"
)


class LocalAdmin(BaseHTTPRequestHandler):
    def setup(self):
        super().setup()
        self.connection.settimeout(4)

    def log_message(self, *_):
        # Keep browser paths and query strings out of the launcher log.
        pass

    def send_content(self, status, content=b"", kind="text/plain"):
        self.send_response(status)
        self.send_header("Content-Type", kind + "; charset=utf-8")
        self.send_header("Cache-Control", "private, no-store")
        self.send_header("Content-Security-Policy", CSP)
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("X-Robots-Tag", "noindex, nofollow")
        self.send_header("Content-Length", str(len(content)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(content)

    def do_GET(self):
        port = self.server.server_port
        if self.headers.get_all("Host") not in ([f"localhost:{port}"], [f"{HOST}:{port}"]):
            self.send_content(403)
            return
        if self.path == "/config.json":
            self.send_content(200, self.server.orbita_config, "application/json")
            return
        allowed = FILES.get(self.path)
        if allowed is None:
            self.send_content(404)
            return
        name, kind = allowed
        self.send_content(200, (ROOT / name).read_bytes(), kind)

    do_HEAD = do_GET

    def do_POST(self):
        self.send_content(405)


def config():
    path = ROOT / "config.json"
    try:
        if path.exists():
            if path.stat().st_size > 2048:
                raise ValueError()
            value = json.loads(path.read_text(encoding="utf-8-sig"))
            if not isinstance(value, dict) or set(value) != {"publishableKey"}:
                raise ValueError()
            key = value["publishableKey"]
        else:
            key = input("Публичный ключ тестового Supabase (sb_publishable_…): ").strip()
        if not isinstance(key, str) or not re.fullmatch(r"sb_publishable_[A-Za-z0-9_-]{16,240}", key):
            raise ValueError()
        return json.dumps({"publishableKey": key}).encode("utf-8")
    except (OSError, EOFError, ValueError):
        raise SystemExit("Нужен корректный публичный ключ orbita-mobile-test.") from None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--port", type=int, default=8770)
    parser.add_argument("--no-browser", action="store_true")
    options = parser.parse_args()
    settings = config()
    try:
        with ThreadingHTTPServer((HOST, options.port), LocalAdmin) as server:
            server.orbita_config = settings
            address = f"http://localhost:{server.server_port}/"
            print(f"Диспетчерская открыта на {address}", flush=True)
            if not options.no_browser:
                webbrowser.open(address)
            server.serve_forever()
    except KeyboardInterrupt:
        pass
    except OSError:
        raise SystemExit("Не удалось открыть локальный порт. Проверьте, открыта ли другая копия панели.") from None


if __name__ == "__main__":
    main()

"""One-title temporary MSX playback test, no browser automation or video proxy.
Candidate URLs and access token are supplied only in Render environment variables.
"""
import hmac
import json
import os
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit


def valid_hls(raw):
    p = urlsplit(raw)
    if p.scheme != "https" or not p.hostname or p.username or p.password or ".m3u8" not in p.path.lower() or any(ord(c) < 32 for c in raw):
        raise ValueError("Invalid HLS URL")
    return raw


TOKEN = os.environ.get("MSX_TEST_TOKEN", "")
BASE = os.environ.get("RENDER_EXTERNAL_URL", "http://127.0.0.1:10000").rstrip("/")
EXPIRY = int(os.environ.get("MSX_TEST_EXPIRES_AT", "0"))
LINKS = [valid_hls(os.environ[k]) for k in ("SINTEL_MASTER", "SINTEL_VARIANT")]
if len(TOKEN) < 20 or not EXPIRY:
    raise SystemExit("Missing test access configuration")


def content():
    return {
        "type": "pages",
        "headline": "Синтел (2010) — HLS тест",
        "template": {"type": "default", "layout": "0,0,6,3"},
        "items": [
            {"layout": "0,0,6,3", "title": "Master HLS", "titleFooter": "3 варианта качества • авто", "text": "Казахстан, TinyBrowser • CC BY 3.0", "action": "video:" + LINKS[0], "playerLabel": "Синтел — master"},
            {"layout": "6,0,6,3", "title": "Variant HLS", "titleFooter": "14:48 • фиксированное качество", "text": "Казахстан, TinyBrowser • CC BY 3.0", "action": "video:" + LINKS[1], "playerLabel": "Синтел — variant"},
        ],
    }


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        # Do not log bearer capability paths or temporary HLS URLs.
        pass

    def reply(self, body, status=200, head=False):
        raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        self.send_header("Cache-Control", "no-store, private")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Robots-Tag", "noindex, nofollow, noarchive")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if not head:
            self.wfile.write(raw)

    def handle_get(self, head=False):
        path = urlsplit(self.path).path
        if path == "/healthz":
            return self.reply({"status":"ok", "mode":"sintel-two-hls-candidates", "active":time.time()<EXPIRY}, head=head)
        parts = path.split("/")
        if len(parts) != 4 or parts[1] != "t" or not hmac.compare_digest(parts[2], TOKEN):
            return self.reply({"error":"Not found"}, 404, head)
        if time.time() >= EXPIRY:
            return self.reply({"error":"Test expired"}, 410, head)
        if parts[3] == "start.json":
            return self.reply({"name":"Синтел • TinyBrowser KZ", "version":"1.0.0", "parameter":"content:" + BASE + "/t/" + TOKEN + "/content.json"}, head=head)
        if parts[3] == "content.json":
            return self.reply(content(), head=head)
        return self.reply({"error":"Not found"}, 404, head)

    def do_GET(self):
        self.handle_get()

    def do_HEAD(self):
        self.handle_get(head=True)

    def do_OPTIONS(self):
        return self.reply({}, 200, True)


if __name__ == "__main__":
    print("MSX Sintel test server ready (direct HLS, no proxy)", flush=True)
    ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("PORT", "10000"))), Handler).serve_forever()

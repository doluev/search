"""Offline Chromium smoke test using only a local synthetic HLS request."""
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from playwright.sync_api import sync_playwright


class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == '/':
            body = b"<html><body><script>fetch('/sample.m3u8').then(r=>r.text()).then(t=>{document.body.textContent=t;})</script></body></html>"
            mime = 'text/html'
        elif self.path == '/sample.m3u8':
            body = b'#EXTM3U\n#EXT-X-ENDLIST\n'
            mime = 'application/vnd.apple.mpegurl'
        else:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', mime)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def main():
    server = ThreadingHTTPServer(('127.0.0.1', 0), Fixture)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f'http://127.0.0.1:{server.server_port}'
    seen = []
    try:
        with sync_playwright() as playwright:
            options = {'headless': True, 'args': ['--disable-dev-shm-usage']}
            if os.environ.get('PLAYWRIGHT_CHROMIUM_EXECUTABLE'):
                options['executable_path'] = os.environ['PLAYWRIGHT_CHROMIUM_EXECUTABLE']
            browser = playwright.chromium.launch(**options)
            try:
                page = browser.new_page()
                page.on('request', lambda req: seen.append(req.url) if req.url == base + '/sample.m3u8' else None)
                page.goto(base, wait_until='domcontentloaded', timeout=10000)
                page.wait_for_function("document.body.textContent.includes('#EXTM3U')", timeout=10000)
                assert seen == [base + '/sample.m3u8'], seen
            finally:
                browser.close()
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=3)
    print('Chromium HLS network event smoke test PASS')


if __name__ == '__main__':
    main()

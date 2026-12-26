"""Integration test: real localhost HTTPS 307s, Playwright-compatible request chain, no media retrieval."""
import os
import ssl
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urljoin
from urllib.error import HTTPError
from urllib.request import build_opener, HTTPSHandler, HTTPRedirectHandler, urlopen
from types import SimpleNamespace

from tinybrowser_probe import parse_manifest, request_redirect_chain, remember_redirects, choose_master_candidates


MASTER = b"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=600000,RESOLUTION=640x360\n/quality/360.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=1280x720\n/quality/720.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1920x1080\n/quality/1080.m3u8\n"
VOD = ("#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-TARGETDURATION:8\n" +
       "".join(f"#EXTINF:8.0,\nsegment{i}.ts\n" for i in range(111)) + "#EXT-X-ENDLIST\n").encode()

class Handler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass
    def do_GET(self):
        if self.path in ["/start.m3u8", "/quality/360.m3u8", "/quality/720.m3u8", "/quality/1080.m3u8"]:
            dest = "/cdn/master.m3u8" if self.path == "/start.m3u8" else self.path.replace("/quality/", "/cdn/")
            self.send_response(307)
            self.send_header("Location", dest)
            self.end_headers()
            self.server.redirects += 1
        elif self.path == "/":
            self.reply(b"<html><title>Local HLS test</title></html>", "text/html")
        elif self.path == "/cdn/master.m3u8":
            self.reply(MASTER, "application/vnd.apple.mpegurl")
        elif self.path in ["/cdn/360.m3u8", "/cdn/720.m3u8", "/cdn/1080.m3u8"]:
            self.reply(VOD, "application/vnd.apple.mpegurl")
        else:
            if ".ts" in self.path:
                self.server.media_requests += 1
            self.send_error(404)
    def reply(self, body, mime):
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

def main():
    with tempfile.TemporaryDirectory() as td:
        cert, key = Path(td)/"cert.pem", Path(td)/"key.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-subj", "/CN=localhost", "-keyout", str(key), "-out", str(cert)],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.redirects = server.media_requests = 0
        tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        tls.load_cert_chain(cert, key)
        server.socket = tls.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        base = f"https://127.0.0.1:{server.server_port}"
        manifests, redirects, pending = {}, {}, []
        try:
            def observed(url):
                class LogRedirect(HTTPRedirectHandler):
                    def __init__(self):
                        super().__init__()
                        self.urls = [url]
                    def redirect_request(self, req, fp, code, msg, headers, newurl):
                        self.urls.append(newurl)
                        return super().redirect_request(req,fp,code,msg,headers,newurl)
                log = LogRedirect()
                opener = build_opener(HTTPSHandler(context=ssl._create_unverified_context()), log)
                with opener.open(url, timeout=5) as response:
                    final=response.geturl()
                    parsed=parse_manifest(final,response.read(1024*1024))
                assert parsed is not None
                # Adapter with Playwright's request shape; URL chain came from real HTTP 307s.
                previous=None
                for hop in log.urls:
                    previous=SimpleNamespace(url=hop,redirected_from=previous)
                chain=request_redirect_chain(previous)
                assert chain[-1]==final
                remember_redirects(redirects,chain)
                manifests[final]=parsed
                return parsed
            master=observed(base+"/start.m3u8")
            for child in master.variants:
                observed(child)
            result=master.url
            picked=choose_master_candidates(manifests,redirects)
            assert len(picked)==1 and picked[0]["url"]==result==base+"/cdn/master.m3u8",picked
            assert picked[0]["seconds"]==888 and picked[0]["confirmed_variants"]==3,picked
            assert server.redirects==4 and server.media_requests==0
            os.environ.update(MSX_TEST_TOKEN="fake-test-token-123456789",MSX_TEST_PIN="12345678",
                              MSX_TEST_EXPIRES_AT="9999999999",TINYFISH_API_KEY="")
            import app, time
            assert app.accept_bridge("100.1",{"event":"begin"})[1]==200
            assert app.accept_bridge("100.1",{"event":"ready","links":picked,"captured":time.time()})[1]==200
            job=app.BRIDGE_RUNS["100.1"]
            assert [q["height"] for q in picked[0]["qualities"]]==[1080,720,360]
            appserver=ThreadingHTTPServer(("127.0.0.1",0),app.Handler)
            app.BASE=f"http://127.0.0.1:{appserver.server_port}"
            thread2=threading.Thread(target=appserver.serve_forever,daemon=True);thread2.start()
            try:
                menu=app.bridge_menu()
                assert [i["title"] for i in menu["items"][:3]]==["1080p","720p","360p"]
                path=app.protected_url(f"master-{job}-1.m3u8")
                try: urlopen(path,timeout=5); raise AssertionError("unselected master served")
                except HTTPError as exc: assert exc.code==410
                assert app.quality_page(job,1)["headline"]=="Синтел — 720p"
                resolved=app.resolve(job,1)
                assert resolved=={"url":path}
                with urlopen(path,timeout=5) as res:
                    assert res.headers.get("Content-Type")=="application/vnd.apple.mpegurl"
                    data=res.read()
                assert base.encode()+b"/cdn/720.m3u8" in data
                assert b"1080.m3u8" not in data and b"360.m3u8" not in data
                assert parse_manifest(result,data).variants==(base+"/cdn/720.m3u8",)
                assert server.media_requests==0
                print("PASS: real HTTPS 307 x4; 888 s; 3/3 qualities; select 720p; only 720p in HTTP virtual Master; media requests=0")
            finally:
                appserver.shutdown();appserver.server_close();thread2.join()

        finally:
            server.shutdown()
            server.server_close()
            thread.join()

if __name__=="__main__":
    main()

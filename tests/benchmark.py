"""Local-only HTTP/resource benchmark; never load-test an external source."""
import concurrent.futures
import json
import math
import os
from pathlib import Path
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import requests
import server

BASE = "http://127.0.0.1:5000"
TOKEN = os.environ["MSX_API_TOKEN"]
MIB = 1024 ** 2

def memory_mib():
    return round(int(Path("/sys/fs/cgroup/memory.current").read_text()) / MIB, 1)

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/master.m3u8":
            body = b"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-ENDLIST\n"
            content_type = "application/vnd.apple.mpegurl"
        else:
            body = b'<html><head><title>Local fixture</title></head><body><script>fetch("/master.m3u8")</script></body></html>'
            content_type = "text/html"
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass

def call(path, **params):
    return requests.get(BASE + path, params={"token": TOKEN, **params}, timeout=10)

def batch(movie_id, workers, total=40):
    def request(i):
        start = time.monotonic()
        r = call("/video.json", id=movie_id) if i % 2 else call("/health")
        assert r.status_code == 200
        if i % 2:
            assert r.json()["items"][0]["action"].startswith("video:")
        return (time.monotonic() - start) * 1000
    start = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        values = sorted(pool.map(request, range(total)))
    return {"concurrency":workers, "requests":total, "p50_ms":round(values[math.ceil(total*.5)-1],1), "p95_ms":round(values[math.ceil(total*.95)-1],1), "max_ms":round(values[-1],1), "requests_per_second":round(total/(time.monotonic()-start),1)}

def main():
    httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    try:
        local = "http://127.0.0.1:" + str(httpd.server_port)
        cached_id = server.cache_movie(local + "/cached")
        server.set_status(cached_id, "completed", {"title":"Local fixture","links":[local+"/master.m3u8"]})
        assert call("/health").status_code == 200
        idle = memory_mib()
        print("BENCH_IDLE_MIB", idle, flush=True)
        for workers in (1,4,8):
            print("BENCH_HTTP", json.dumps(batch(cached_id,workers)), flush=True)
        job_id = server.cache_movie(local + "/")
        peak = [memory_mib()]
        stop = threading.Event()
        def sample():
            while not stop.wait(.05):
                peak[0] = max(peak[0],memory_mib())
        sampler = threading.Thread(target=sample, daemon=True)
        sampler.start()
        start = time.monotonic()
        try:
            assert call("/video.json", id=job_id).status_code == 200
            during = batch(cached_id, 8)
            deadline = start + 45
            while time.monotonic() < deadline:
                entry = server.cache_get(job_id)
                if entry["status"] in ("completed","failed"):
                    break
                time.sleep(.1)
            assert entry["status"] == "completed", entry["status"]
            result = call("/video.json", id=job_id)
            assert result.json()["items"][0]["action"] == "video:" + local + "/master.m3u8"
        finally:
            stop.set()
            sampler.join()
        print("BENCH_BROWSER", json.dumps({"peak_mib":peak[0],"job_seconds":round(time.monotonic()-start,2),"concurrent_http":during}), flush=True)
        time.sleep(2)
        print("BENCH_AFTER_MIB", memory_mib(), flush=True)
    finally:
        httpd.shutdown()
        httpd.server_close()

if __name__ == "__main__":
    main()

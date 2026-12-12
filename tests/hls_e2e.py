"""End-to-end HLS test, with locally generated, rights-clear video and audio."""
import functools
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer

def run(*args):
    return subprocess.run(args, check=True, capture_output=True, text=True, timeout=60).stdout

with tempfile.TemporaryDirectory() as d:
    root = Path(d)
    media = root / "media"
    media.mkdir()
    run("ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000", "-t", "8", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-preset", "fast", "-g", "50", "-keyint_min", "50", "-sc_threshold", "0", "-c:a", "aac", "-b:a", "96k", "-f", "hls", "-hls_time", "2", "-hls_playlist_type", "vod", "-hls_segment_filename", str(media / "segment%03d.ts"), str(media / "index.m3u8"))
    (media / "master.m3u8").write_text("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=640x360\nindex.m3u8\n")
    (media / "index.html").write_text('<html><head><title>Generated HLS test</title></head><body><script>fetch("/master.m3u8")</script></body></html>')
    seen = []
    class Handler(SimpleHTTPRequestHandler):
        def do_GET(self):
            seen.append(self.path)
            super().do_GET()
        def log_message(self, *args):
            pass
    httpd = ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Handler, directory=str(media)))
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    try:
        base = "http://127.0.0.1:" + str(httpd.server_port)
        os.environ["CACHE_DB"] = str(root / "test.sqlite3")
        os.environ["MSX_API_TOKEN"] = "hls-test"
        import server
        movie_id = server.cache_movie(base + "/index.html")
        client = server.app.test_client()
        args = {"id": movie_id, "token": "hls-test"}
        assert client.get("/video.json", query_string=args).status_code == 200
        deadline = time.monotonic() + 50
        while time.monotonic() < deadline:
            entry = server.cache_get(movie_id)
            if entry["status"] in ("completed", "failed"):
                break
            time.sleep(.2)
        assert entry["status"] == "completed", entry["status"]
        response = client.get("/video.json", query_string=args)
        assert response.status_code == 200
        action = response.json["items"][0]["action"]
        assert action == "video:" + base + "/master.m3u8"
        url = action.removeprefix("video:")
        info = json.loads(run("ffprobe", "-v", "error", "-show_streams", "-show_format", "-of", "json", url))
        video = next(x for x in info["streams"] if x["codec_type"] == "video")
        audio = next(x for x in info["streams"] if x["codec_type"] == "audio")
        assert video["codec_name"] == "h264" and video["width"] == 640 and video["height"] == 360
        assert audio["codec_name"] == "aac"
        assert 7.5 <= float(info["format"]["duration"]) <= 8.5
        progress = run("ffmpeg", "-hide_banner", "-loglevel", "error", "-xerror", "-progress", "pipe:1", "-i", url, "-map", "0:v:0", "-map", "0:a:0", "-f", "null", "-")
        frames = [int(x.split("=")[1]) for x in progress.splitlines() if x.startswith("frame=")]
        assert frames and frames[-1] == 200, frames
        assert "progress=end" in progress
        segments = sorted(set(x for x in seen if x.endswith(".ts")))
        assert len(segments) == 4, segments
        print("HLS END TO END: PASS", json.dumps({"duration_seconds": float(info["format"]["duration"]), "video_codec": video["codec_name"], "audio_codec": audio["codec_name"], "width": video["width"], "height": video["height"], "decoded_frames": frames[-1], "segments": len(segments), "master_requested": "/master.m3u8" in seen, "variant_requested": "/index.m3u8" in seen}), flush=True)
    finally:
        httpd.shutdown()
        httpd.server_close()

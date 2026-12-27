"""PIN-gated, on-demand playback test of CC BY 3.0 film Sintel; no media proxy."""
import hmac
import hashlib
from pathlib import Path
import math
import importlib.util
from importlib.metadata import version
import sys
import json
import os
import re
import secrets
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit, urljoin

from tinybrowser_probe import scrape_open_film, parse_manifest, hls_attrs, _safe_manifest_url
from bridge_auth import authenticate

TOKEN = os.environ.get("MSX_TEST_TOKEN", "")
PIN = os.environ.get("MSX_TEST_PIN", "")
BASE = os.environ.get("RENDER_EXTERNAL_URL", "http://127.0.0.1:10000").rstrip("/")
EXPIRY = int(os.environ.get("MSX_TEST_EXPIRES_AT", "0"))
if len(TOKEN) < 20 or not EXPIRY:
    raise SystemExit("Missing test access configuration")
PIN_ENABLED = len(PIN) == 8 and PIN.isascii() and PIN.isdigit()
KEY_READY = bool(os.environ.get("TINYFISH_API_KEY", "").strip())
CLIENT_READY = importlib.util.find_spec("playwright") is not None
VERSION = "1.3.2"
CONTROL_HLS = "https://demo-public.gvideo.io/videos/2675_w6nGXEimHz4Z6t1j/master.m3u8"
CONTROL_BUNNY = "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8"
PIN_LOCK, JOB_LOCK = threading.Lock(), threading.RLock()
FAILURES, JOBS = [], {}
BRIDGE_RUNS = {}
RUN_LIMIT = 4
HOLD_SECONDS = 45
MAX_LINK_AGE = 100
MAX_CAPTURE_WAIT = 170
STAGES = {
    "github_start": "GitHub Actions запустил получение ссылки",
    "session_start": "Создаём браузер TinyFish",
    "country_check": "Проверяем казахстанский IP",
    "film_loading": "Открываем страницу фильма",
    "film_loaded": "Страница загружена",
    "watch_clicked": "Нажали Смотреть; ждём плеер",
    "play_clicked": "Нажали Play в плеере; ждём HLS",
    "audio_selected": "Выбрана оригинальная озвучка",
}

def valid_hls(raw):
    p = urlsplit(raw)
    if p.scheme != "https" or not p.hostname or p.username or p.password or ".m3u8" not in p.path.lower() or any(ord(c) < 32 for c in raw):
        raise ValueError("Invalid HLS URL")
    return raw

def tv_index(base, raw, duration):
    if not isinstance(raw,str) or len(raw.encode())>524288:
        raise ValueError("Invalid index")
    vod = parse_manifest(base,raw.encode())
    if not vod or vod.kind!="film-length-vod" or abs(vod.seconds-duration)>0.1:
        raise ValueError("Invalid duration")
    def absolute(uri):
        u=urljoin(base,uri)
        if not _safe_manifest_url(u) or any(ord(c)<33 or c=='"' for c in u):
            raise ValueError("Invalid media URI")
        return u
    lines=[]
    count=0
    for line in raw.strip().splitlines():
        line=line.strip()
        if not line:
            continue
        if not line.startswith("#"):
            line=absolute(line)
            count+=1
        elif "URI=" in line:
            if not line.startswith("#EXT-X-MAP:") or not re.search(r'URI="[^"]+"',line):
                raise ValueError("Unsupported URI tag")
            line=re.sub(r'URI="([^"]+)"',lambda m:'URI="'+absolute(m[1])+'"',line)
        lines.append(line)
    if not count or count!=sum(l.startswith("#EXTINF:") for l in lines):
        raise ValueError("Invalid segment count")
    return "\n".join(lines)+"\n"


def validated_master(candidates):
    """Fail closed: exactly one verified Master; never a Variant or segment."""
    if not isinstance(candidates, list) or len(candidates) != 1:
        raise ValueError("Expected one master")
    c = candidates[0]
    if not isinstance(c, dict) or c.get("kind") != "master":
        raise ValueError("Missing master")
    url, seconds = c["url"], c["seconds"]
    variants, verified = c["variants"], c["confirmed_variants"]
    if not isinstance(url, str) or len(url) > 8192:
        raise ValueError("Invalid URL")
    if type(seconds) not in (int, float) or not math.isfinite(seconds) or not 720 <= seconds <= 1050:
        raise ValueError("Invalid film duration")
    if type(variants) is not int or type(verified) is not int or not 1 <= verified <= variants <= 80:
        raise ValueError("Invalid variant evidence")
    qualities = c.get("qualities")
    if not isinstance(qualities, list) or not 1 <= len(qualities) <= 8 or len(qualities) != verified:
        raise ValueError("Invalid quality list")
    clean = []
    for q in qualities:
        if not isinstance(q, dict):
            raise ValueError("Invalid quality")
        playlist, duration = q["playlist"],q["seconds"]
        height, bandwidth, codecs = q["height"],q["bandwidth"],q["codecs"]
        if not isinstance(playlist,str) or len(playlist.encode())>32768 or "\r" in playlist:
            raise ValueError("Invalid quality master size")
        if type(duration) not in (int,float) or not math.isfinite(duration) or not 720<=duration<=1050:
            raise ValueError("Invalid quality duration")
        if type(height) is not int or not 0<=height<=16384 or type(bandwidth) is not int or not 1<=bandwidth<=1000000000:
            raise ValueError("Invalid quality metrics")
        if not isinstance(codecs,str) or len(codecs)>256:
            raise ValueError("Invalid codecs")
        parsed = parse_manifest(url,playlist.encode())
        if not parsed or parsed.kind!="master" or len(parsed.variants)!=1 or len(parsed.entries)!=1:
            raise ValueError("Not a single-quality master")
        for line in playlist.splitlines():
            if line.startswith("#EXT-X-MEDIA:"):
                media_uri=hls_attrs(line).get("URI")
                if media_uri and not _safe_manifest_url(media_uri):
                    raise ValueError("Invalid auxiliary rendition")
            elif line.startswith("#") and not (line=="#EXTM3U" or line=="#EXT-X-INDEPENDENT-SEGMENTS" or
                    line.startswith(("#EXT-X-STREAM-INF:","#EXT-X-VERSION:"))):
                raise ValueError("Unexpected playlist tag")
            elif line and not line.startswith("#"):
                valid_hls(line)
        clean.append({"playlist":playlist,"seconds":duration,"height":height,"bandwidth":bandwidth,"codecs":codecs})
        if "vod" in q:
            clean[-1]["vod"]=tv_index(parsed.variants[0],q["vod"],duration)
    return {"url": valid_hls(url), "kind": "master", "seconds": seconds,
            "variants": variants, "confirmed_variants": verified,
            "qualities": clean}


def quality_label(q):
    return f"{q['height']}p" if q["height"] else f"{q['bandwidth']/1000000:.1f} Мбит/с"


def tile(title, footer, action, layout="0,0,6,3", **kwargs):
    return {"layout": layout, "title": title, "titleFooter": footer, "action": action, **kwargs}

def page(headline, items, hint=""):
    return {"type": "pages", "headline": headline, "hint": hint, "flag": "sintel-live",
            "template": {"type": "default", "layout": "0,0,6,3"}, "items": items}

def protected_url(endpoint):
    return BASE + "/t/" + TOKEN + "/" + endpoint

def status_url(job_id):
    return protected_url("job-" + job_id + ".json") + "?r=" + secrets.token_hex(4)

def bridge_url():
    return protected_url("bridge.json") + "?r=" + secrets.token_hex(4)

def refresh_bridge():
    return "replace:content:sintel-live:" + bridge_url()

def tick_bridge():
    now = time.time()
    for job in JOBS.values():
        if job.get("via") == "github" and job["running"] and now-job["started"] > 330:
            job["running"] = False
            if job["state"] != "ready":
                job["state"] = "failed"

def bridge_menu():
    with JOB_LOCK:
        tick_bridge()
        job = next((j.copy() for j in reversed(list(JOBS.values())) if j.get("via")=="github"), None)
    if job and (job["running"] or (job["state"]=="ready" and time.time()-job["captured"]<=MAX_LINK_AGE)):
        return job_page(job["id"])
    hint = "Ожидаем контрольный запуск GitHub Actions. Нажми OK для обновления."
    if job:
        hint = "Прошлый запуск завершён или ссылка устарела. Нужен свежий запуск GitHub."
    return page("Синтел — GitHub Actions",
                [tile("Проверить готовность", "Ожидаем свежую ссылку", refresh_bridge())], hint)

def accept_bridge(run, data):
    """Only call after authenticating the exact GitHub Actions identity."""
    event = data.get("event")
    if event not in ("begin", "ready", "finish"):
        return {"error":"Invalid event"},400
    with JOB_LOCK:
        tick_bridge()
        jid = BRIDGE_RUNS.get(run)
        if event == "begin":
            if jid:
                # Idempotent but never restart a completed run.
                return {"ok":True,"running":JOBS[jid]["running"]},200
            if len(JOBS)>=RUN_LIMIT or any(j["running"] for j in JOBS.values()):
                return {"error":"Test busy or limit reached"},409
            jid = secrets.token_urlsafe(16)
            JOBS[jid] = {"id":jid,"via":"github","state":"running","running":True,
                         "started":time.time(),"phase":"github_start"}
            BRIDGE_RUNS[run] = jid
            print("GITHUB_BRIDGE_BEGIN",flush=True)
            return {"ok":True,"running":True},200
        if not jid:
            return {"error":"Unknown run"},404
        job = JOBS[jid]
        if event == "finish":
            job["running"] = False
            if job["state"] != "ready":
                job["state"] = "failed"
            print("GITHUB_BRIDGE_FINISH",flush=True)
            return {"ok":True},200
        if job["state"] == "ready":
            return {"ok":True},200  # replay is harmless; do not extend freshness
        if not job["running"]:
            return {"error":"Run not active"},409
        candidates = data.get("links")
        captured = data.get("captured")
        if type(captured) not in (int,float) or not math.isfinite(captured) or not -5 <= time.time()-captured <= 30:
            return {"error":"Invalid or stale capture"},400
        try:
            clean = [validated_master(candidates)]
        except (ValueError,TypeError,KeyError,AttributeError,OverflowError):
            return {"error":"Invalid master evidence"},400
        job.update(state="ready",links=clean,captured=min(captured,time.time()))
        print("GITHUB_BRIDGE_READY count="+str(len(clean)),flush=True)
        return {"ok":True},200

def content():
    items = [tile("GitHub Actions", "Свежая HLS-ссылка", "content:"+bridge_url())]
    with JOB_LOCK:
        tick_bridge()
        used = len(JOBS)
        active = next((j for j in JOBS.values() if j["running"]), None)
        if active:
            items.append(tile("Текущая сессия", "Проверить её готовность",
                "content:" + status_url(active["id"]), "6,0,6,3"))
        elif KEY_READY and CLIENT_READY and used < RUN_LIMIT:
            items.append(tile("Render напрямую", "Контрольный тест",
                              "content:" + protected_url("prepare-" + secrets.token_urlsafe(16) + ".json"),"6,0,6,3"))
    items.append(tile("Контрольный HLS", "Синтел • Gcore", "video:resolve:" + protected_url("control.json"),
                      "0,3,6,3", playerLabel="Синтел — контрольный HLS"))
    items.append(tile("Контрольный HLS 2", "Big Buck Bunny • Mux", "video:resolve:" + protected_url("control-bunny.json"),
                      "6,3,6,3", playerLabel="Big Buck Bunny — контрольный HLS"))
    return page("Синтел — v" + VERSION, items,
                f"Открытая лицензия CC BY 3.0. Запусков: {used}/{RUN_LIMIT}.")

def run_capture(job_id):
    def progress(stage):
        if stage in STAGES:
            with JOB_LOCK:
                JOBS[job_id]["phase"] = stage

    def captured(candidates):
        try:
            clean = [validated_master(candidates)]
        except (KeyError, ValueError, TypeError, OverflowError):
            return
        with JOB_LOCK:
            JOBS[job_id].update(state="ready", links=clean, captured=time.time())
        print("LIVE_CAPTURE_READY count=" + str(len(clean)), flush=True)
    try:
        # Keep the originating browser alive briefly, without relaying media.
        scrape_open_film(max_wait=MAX_CAPTURE_WAIT, on_capture=captured,
                         hold_seconds=HOLD_SECONDS, on_progress=progress, master_only=True)
    except Exception as exc:
        # Never log Playwright exceptions: they may contain secret URLs.
        print("LIVE_CAPTURE_ERROR " + type(exc).__name__, flush=True)
    finally:
        with JOB_LOCK:
            job = JOBS[job_id]
            job["running"] = False
            if job["state"] != "ready":
                job["state"] = "failed"
        print("LIVE_CAPTURE_FINISHED", flush=True)

def prepare(job_id, head=False):
    if not KEY_READY or not CLIENT_READY:
        return content()
    with JOB_LOCK:
        tick_bridge()
        if job_id in JOBS:
            return job_page(job_id)
        active = next((j for j in JOBS.values() if j["running"]), None)
        if active:
            return job_page(active["id"])
        if len(JOBS) >= RUN_LIMIT:
            return page("Лимит тестовых запусков исчерпан", [], "Не расходуем дополнительные кредиты")
        if head:
            return page("Синтел", [], "Запуск только по GET")
        JOBS[job_id] = {"id": job_id, "state": "running", "running": True,
                        "started": time.time(), "phase": "session_start"}
        threading.Thread(target=run_capture, args=(job_id,), daemon=True).start()
    return job_page(job_id)

def job_page(job_id):
    with JOB_LOCK:
        tick_bridge()
        job = JOBS.get(job_id, {}).copy()
    if not job:
        return page("Сессия не найдена", [tile("В меню", "", "content:" + protected_url("content.json"))])
    reload_action = "replace:content:sintel-live:" + status_url(job_id)
    if job["state"] == "running":
        elapsed = max(0, int(time.time() - job["started"]))
        stage = STAGES.get(job.get("phase"), "Ожидаем браузер")
        return page("Получаем свежую HLS-ссылку", [tile("Проверить готовность", f"Прошло {elapsed} сек.", reload_action)],
                    stage + ". Нажми OK для обновления.")
    if job["state"] == "ready":
        age = max(0, int(time.time() - job["captured"]))
        if age <= MAX_LINK_AGE:
            link = job["links"][0]
            items = []
            for n,q in enumerate(link["qualities"]):
                items.append(tile(quality_label(q), f"{q['bandwidth']/1000000:.1f} Мбит/с",
                    "content:"+protected_url(f"quality-{job_id}-{n}.json"),
                    layout=f"{6*(n%2)},{3*(n//2)},6,3"))
            items.append(tile("В меню", "", "content:"+protected_url("content.json"),
                              layout=f"0,{3*((len(link['qualities'])+1)//2)},12,2"))
            return page("Выберите качество",items,
                        f"Проверено {link['confirmed_variants']}/{link['variants']} • выберите качество и нажмите Воспроизвести.")
        return page("Ссылка больше не свежая", [tile("В меню", "Новый запуск по кнопке", "content:" + protected_url("content.json"))])
    return page("Свежая ссылка не найдена", [tile("В меню", "Повторить вручную", "content:" + protected_url("content.json"))],
                "Браузер завершён. Последний этап: " + STAGES.get(job.get("phase"), "неизвестно"))

def quality_page(job_id, index):
    with JOB_LOCK:
        job=JOBS.get(job_id)
        if not job or job["state"]!="ready" or time.time()-job["captured"]>MAX_LINK_AGE:
            return page("Ссылка устарела",[tile("В меню","","content:"+protected_url("content.json"))])
        qs=job["links"][0]["qualities"]
        if not 0<=index<len(qs):
            return page("Качество не найдено",[])
        q=qs[index]
        mins,secs=divmod(int(q["seconds"]),60)
        return page("Синтел — "+quality_label(q),[
            tile("Воспроизвести",f"{mins}:{secs:02d} • {q['bandwidth']/1000000:.1f} Мбит/с",
                 "video:resolve:"+protected_url(f"resolve-{job_id}-{index}.json"),
                 layout="0,0,12,3",playerLabel="Синтел — "+quality_label(q)),
            tile("Выбрать другое качество","","content:"+status_url(job_id),layout="0,3,12,2")])

def resolve(job_id, index, head=False):
    with JOB_LOCK:
        job=JOBS.get(job_id)
        if not job or job["state"]!="ready" or time.time()-job["captured"]>MAX_LINK_AGE:
            return {"error":"Ссылка устарела. Запусти новый тест."}
        qs=job["links"][0]["qualities"]
        if not 0<=index<len(qs):
            return {"error":"Нет такого качества"}
        q=qs[index]
        if not head:
            job.setdefault("selected",{})[index]=time.time()
            print("MSX_RESOLVE_QUALITY "+json.dumps({"height":q["height"],"bandwidth":q["bandwidth"],
                "age_s":round(time.time()-job["captured"],1),"browser_open":job["running"],"via":job.get("via","render")}),flush=True)
        return {"url":protected_url(f"master-{job_id}-{index}.m3u8")}

def master_playlist(job_id,index,media=False):
    with JOB_LOCK:
        job=JOBS.get(job_id)
        if not job or job["state"]!="ready" or index not in job.get("selected",{}):
            return None
        if time.time()-job["selected"][index]>7200:
            return None
        qs=job["links"][0]["qualities"]
        if not 0<=index<len(qs):
            return None
        q=qs[index]
        if media:
            return q.get("vod")
        if "vod" not in q:
            return q["playlist"]
        rows=q["playlist"].strip().splitlines()
        rows[-1]=protected_url(f"vod-{job_id}-{index}.m3u8")
        return "\n".join(rows)+"\n"


def input_result(message):
    return {"headline": "Синтел — HLS тест", "hint": message,
            "template": {"type": "separate", "layout": "0,0,8,2"}, "items": []}

def unlock(value, head=False):
    if not PIN_ENABLED:
        return input_result("Тест не настроен")
    if len(value) != 8 or not value.isascii() or not value.isdigit():
        return input_result("Введите 8 цифр и подтвердите")
    with PIN_LOCK:
        now = time.monotonic()
        FAILURES[:] = [t for t in FAILURES if now - t < 300]
        if len(FAILURES) >= 10:
            return input_result("Слишком много попыток. Подождите 5 минут")
        if not hmac.compare_digest(value, PIN):
            if not head:
                FAILURES.append(now)
            return input_result("Неверный код")
    result = content()
    result["template"]["decompress"] = True
    return result

def entry():
    return {"type": "pages", "headline": "Синтел — TinyBrowser KZ • " + VERSION,
        "template": {"type": "button", "layout": "0,0,6,3"},
        "items": [{"icon": "password", "label": "Ввести код",
                   "action": "content:request:interaction:" + BASE +
                   "/msx/unlock?input={INPUT}|secret:8|en|Код доступа к тесту@https://msx.benzac.de/interaction/input.html"}]}

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def reply(self, body, status=200, head=False, mime="application/json; charset=utf-8"):
        raw = json.dumps(body, ensure_ascii=False).encode("utf-8") if mime.startswith("application/json") else body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", mime)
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
        url = urlsplit(self.path)
        path = url.path
        # Temporary, read-only installer delivery; never log the authorization header.
        if path == "/vps-installer":
            auth = self.headers.get("Authorization", "")
            if time.time() >= 1798361301 or not hmac.compare_digest(
                    hashlib.sha256(auth.encode()).hexdigest(),
                    "3619b2d116d7cb63ad7f2f4c07bc4c8b322131abd9b01e475c9a39927641d33e"):
                return self.reply({"error":"Not found"},404,head)
            data = Path(__file__).with_name("doruwa-sintel-msx-vps.sh").read_text(encoding="utf-8")
            return self.reply(data,head=head,mime="application/octet-stream")
        if path == "/healthz":
            return self.reply({"status":"ok", "mode":"sintel-live-hls", "version":VERSION,
                "active":time.time()<EXPIRY, "browser_key_configured":KEY_READY, "playwright_installed":CLIENT_READY,
                "github_bridge":True}, head=head)
        if path in ("/", "/msx/start.json", "/msx/entry.json", "/msx/unlock"):
            if time.time() >= EXPIRY:
                return self.reply({"error":"Test expired"}, 410, head)
            if path in ("/", "/msx/start.json"):
                return self.reply({"name":"Синтел • TinyBrowser KZ", "version":VERSION,
                    "parameter":"content:" + BASE + "/msx/entry.json"}, head=head)
            if path == "/msx/entry.json":
                return self.reply(entry(), head=head)
            return self.reply(unlock(parse_qs(url.query).get("input", [""])[0], head), head=head)
        parts = path.split("/")
        if len(parts) != 4 or parts[1] != "t" or not parts[2].isascii() or not hmac.compare_digest(parts[2], TOKEN):
            return self.reply({"error":"Not found"}, 404, head)
        if time.time() >= EXPIRY:
            return self.reply({"error":"Test expired"}, 410, head)
        action = parts[3]
        if action == "start.json":
            return self.reply({"name":"Синтел • TinyBrowser KZ", "version":VERSION,
                               "parameter":"content:" + protected_url("content.json")}, head=head)
        if action == "content.json":
            return self.reply(content(), head=head)
        if action == "bridge.json":
            return self.reply(bridge_menu(),head=head)
        if action in ("control.json", "control-bunny.json"):
            if not head:
                print("MSX_RESOLVE control_" + ("gcore" if action == "control.json" else "mux"),flush=True)
            return self.reply({"url":CONTROL_HLS if action == "control.json" else CONTROL_BUNNY},head=head)
        match = re.fullmatch(r"prepare-([A-Za-z0-9_-]{22})\.json", action)
        if match:
            return self.reply(prepare(match[1], head), head=head)
        match = re.fullmatch(r"job-([A-Za-z0-9_-]{22})\.json", action)
        if match:
            return self.reply(job_page(match[1]), head=head)
        match = re.fullmatch(r"quality-([A-Za-z0-9_-]{22})-([0-7])\.json", action)
        if match:
            return self.reply(quality_page(match[1],int(match[2])),head=head)
        match = re.fullmatch(r"resolve-([A-Za-z0-9_-]{22})-([0-7])\.json", action)
        if match:
            return self.reply(resolve(match[1],int(match[2]),head),head=head)
        match = re.fullmatch(r"vod-([A-Za-z0-9_-]{22})-([0-7])\.m3u8", action)
        if match:
            vod=master_playlist(match[1],int(match[2]),media=True)
            if vod is None:
                return self.reply({"error":"Index unavailable"},410,head)
            if not head:
                print("MSX_VOD_INDEX index="+match[2]+" segments="+str(vod.count("#EXTINF:")),flush=True)
            return self.reply(vod,head=head,mime="application/vnd.apple.mpegurl")
        match = re.fullmatch(r"master-([A-Za-z0-9_-]{22})-([0-7])\.m3u8", action)
        if match:
            playlist=master_playlist(match[1],int(match[2]))
            if playlist is not None:
                if not head: print("MSX_QUALITY_MASTER_SERVED index="+match[2],flush=True)
                return self.reply(playlist,head=head,mime="application/vnd.apple.mpegurl")
            return self.reply({"error":"Selection not found or expired"},410,head)
        return self.reply({"error":"Not found"}, 404, head)
    def do_GET(self):
        self.handle_get()
    def do_POST(self):
        if self.path != "/msx/bridge":
            return self.reply({"error":"Not found"},404)
        if time.time() >= EXPIRY:
            return self.reply({"error":"Test expired"},410)
        try:
            n = int(self.headers.get("Content-Length","0"))
            if not 0<n<=3145728:
                return self.reply({"error":"Invalid request size"},400)
            run = authenticate(self.headers.get("Authorization"))
        except Exception:
            return self.reply({"error":"Unauthorized"},401)
        try:
            data = json.loads(self.rfile.read(n))
            if not isinstance(data,dict):
                raise ValueError("Not an object")
        except (ValueError,UnicodeError):
            return self.reply({"error":"Invalid JSON"},400)
        body,status = accept_bridge(run,data)
        return self.reply(body,status)
    def do_HEAD(self):
        self.handle_get(head=True)
    def do_OPTIONS(self):
        return self.reply({}, 200, True)

if __name__ == "__main__":
    print("MSX Sintel live test " + VERSION + " (quality selection, one-variant Master, no relay)", flush=True)
    print("RUNTIME Python=" + sys.version.split()[0] + " Playwright=" +
          (version("playwright") if CLIENT_READY else "missing"), flush=True)
    ThreadingHTTPServer(("0.0.0.0", int(os.environ.get("PORT", "10000"))), Handler).serve_forever()

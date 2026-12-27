#!/bin/bash
# Doruwa MSX search test 1.5.2-vps, upgrades only the dedicated temporary test.
# No GitHub Actions, Render, TinyFish, dependency installation or VPN changes.
set -euo pipefail
umask 022
ROOT=/opt/doruwa-sintel-vps-test
ACCOUNT=doruwa-sintel-test
HOMEDIR=/var/lib/doruwa-sintel-test
UNIT=doruwa-sintel-msx-test
CONF=/run/doruwa-sintel-msx-test.env
NGINX=/etc/nginx/conf.d/doruwa-sintel-test.conf
CERT=/etc/letsencrypt/live/48.102.12.23
[ "$(id -u)" -eq 0 ] || { echo "Run as root"; exit 1; }
[ -f "$ROOT/.doruwa-sintel-vps-test" ] && [ -x "$ROOT/venv/bin/python" ] || { echo "Previous Chromium test installation is missing"; exit 1; }
id "$ACCOUNT" >/dev/null
test -r "$CERT/fullchain.pem" && test -r "$CERT/privkey.pem" || { echo "Expected IP TLS certificate missing; no changes made"; exit 1; }
nginx -t
nft list chain inet vps_filter input >/dev/null
if [ -e "$NGINX" ]; then
    grep -Eq 'listen[[:space:]]+9444([[:space:]]|;)' "$NGINX" &&
    grep -q '127.0.0.1:18080' "$NGINX" || { echo "Unexpected existing test Nginx configuration; not overwriting"; exit 1; }
elif ss -H -ltn 'sport = :9444' | grep -q .; then
    echo "Port 9444 is already occupied; no changes made"
    exit 1
fi
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cat > "$STAGE/vps_probe.py" <<'END_vps_probe_py'
from __future__ import annotations
import math,re,contextlib
from dataclasses import dataclass
from urllib.parse import urljoin,urlsplit
MAX_MANIFEST=1048576
MIN_SECONDS=90
MAX_SECONDS=86400

@dataclass(frozen=True)
class Manifest:
    url: str
    kind: str
    seconds: float
    variants: tuple[str, ...]
    entries: tuple[tuple[str, str], ...] = ()
    master_tags: tuple[str, ...] = ()

def parse_manifest(url: str, raw: bytes) -> Manifest | None:
    """Only ordinary unencrypted HLS, with VOD duration or master variants."""
    if len(raw) > MAX_MANIFEST or urlsplit(url).scheme != "https":
        return None
    try:
        lines = raw.decode("utf-8-sig").strip().splitlines()
    except UnicodeError:
        return None
    lines = [line.strip() for line in lines if line.strip()]
    if not lines or lines[0] != "#EXTM3U":
        return None
    if any(line.startswith("#EXT-X-SESSION-KEY:") or
           (line.startswith("#EXT-X-KEY:") and not re.search(r"(?:^|[:,])METHOD=NONE(?:,|$)", line))
           for line in lines):
        return None
    variants = []
    entries = []
    for i, line in enumerate(lines[:-1]):
        if line.startswith("#EXT-X-STREAM-INF:") and not lines[i + 1].startswith("#"):
            candidate = urljoin(url, lines[i + 1])
            if urlsplit(candidate).scheme == "https":
                variants.append(candidate)
                entries.append((candidate, line))
    if variants:
        tags = tuple(line for line in lines if line.startswith(("#EXT-X-MEDIA:", "#EXT-X-VERSION:")) or line == "#EXT-X-INDEPENDENT-SEGMENTS")
        return Manifest(url, "master", 0, tuple(variants), tuple(entries), tags)
    seconds = 0.0
    try:
        for line in lines:
            if line.startswith("#EXTINF:"):
                value = float(line.split(":", 1)[1].split(",", 1)[0])
                if not math.isfinite(value) or value <= 0:
                    return None
                seconds += value
    except (ValueError, OverflowError):
        return None
    if "#EXT-X-ENDLIST" in lines and MIN_SECONDS <= seconds <= MAX_SECONDS:
        return Manifest(url, "film-length-vod", seconds, ())
    return None

def _safe_manifest_url(url: str) -> bool:
    try:
        p = urlsplit(url)
        return (p.scheme == "https" and bool(p.hostname) and not p.username
                and not p.password and not p.fragment and (p.port is None or 1 <= p.port <= 65535))
    except (TypeError, ValueError):
        return False

def hls_attrs(line: str) -> dict[str, str]:
    """Parse HLS quoted values without splitting commas inside CODECS or names."""
    attrs = line.partition(":")[2]
    return {m.group(1): m.group(2).strip('"') for m in
            re.finditer(r'(?:^|,)([A-Z0-9-]+)=("[^"\r\n]*"|[^,\r\n]*)', attrs)}

def quality_master(master: Manifest, entry: str, vod: Manifest) -> dict | None:
    """A virtual Master with only the confirmed quality, retaining referenced rendition groups."""
    if not entry.startswith("#EXT-X-STREAM-INF:") or not _safe_manifest_url(vod.url):
        return None
    attrs = hls_attrs(entry)
    try:
        bandwidth = int(attrs.get("BANDWIDTH", "0"))
        if bandwidth <= 0:
            return None
    except ValueError:
        return None
    group_types = {"AUDIO", "VIDEO", "SUBTITLES", "CLOSED-CAPTIONS"}
    groups = {(k, attrs[k]) for k in group_types if k in attrs and attrs[k] != "NONE"}
    result = ["#EXTM3U"]
    found_groups = set()
    for tag in master.master_tags:
        if tag.startswith("#EXT-X-MEDIA:"):
            a = hls_attrs(tag); group = (a.get("TYPE"), a.get("GROUP-ID"))
            if group not in groups:
                continue
            if "URI" in a:
                uri = urljoin(master.url, a["URI"])
                if not _safe_manifest_url(uri) or '"' in uri:
                    return None
                tag = re.sub(r'(?<=,)URI="[^"]*"', lambda _: 'URI="'+uri+'"', tag, count=1)
                # URI is normally not first, but HLS permits arbitrary attribute order.
                tag = re.sub(r'(?<=:)URI="[^"]*"', lambda _: 'URI="'+uri+'"', tag, count=1)
            found_groups.add(group)
            result.append(tag)
        else:
            result.append(tag)
    if not groups.issubset(found_groups):
        return None
    resolution = attrs.get("RESOLUTION", "")
    match = re.fullmatch(r"(\d{1,5})x(\d{1,5})", resolution)
    height = int(match.group(2)) if match else 0
    codecs = attrs.get("CODECS", "")
    result += [entry, vod.url]
    playlist = "\n".join(result) + "\n"
    if len(playlist.encode()) > 32768:
        return None
    return {"playlist": playlist, "seconds": vod.seconds, "height": height,
            "bandwidth": bandwidth, "codecs": codecs}

def click_exact(frame, labels: tuple[str, ...]) -> bool:
    for label in labels:
        for locator in (frame.get_by_role("button", name=label, exact=True), frame.get_by_text(label, exact=True)):
            try:
                if locator.count() == 1 and locator.is_visible():
                    locator.click(timeout=2000)
                    return True
            except Exception:
                pass
    return False

@contextlib.contextmanager
def local_chrome_context():
    """Fresh system Chromium profile for an explicit VPS diagnostic."""
    from playwright.sync_api import sync_playwright
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path="/usr/bin/chromium", headless=True, chromium_sandbox=True)
        try:
            context = browser.new_context(accept_downloads=False)
            yield context
        finally:
                print("SELFTEST_OK="+name,flush=True)
        browser.close()

END_vps_probe_py
cat > "$STAGE/msx_app.py" <<'END_msx_app_py'
"""PIN-gated MSX search and licensed HLS test; no media proxy."""
import hmac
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

import catalog
import player
TOKEN = os.environ.get("MSX_TEST_TOKEN", "")
PIN = os.environ.get("MSX_TEST_PIN", "")
BASE = os.environ.get("RENDER_EXTERNAL_URL", "http://127.0.0.1:10000").rstrip("/")
EXPIRY = int(os.environ.get("MSX_TEST_EXPIRES_AT", "0"))
if len(TOKEN) < 20 or not EXPIRY:
    raise SystemExit("Missing test access configuration")
PIN_ENABLED = len(PIN) == 8 and PIN.isascii() and PIN.isdigit()
KEY_READY = True
CLIENT_READY = importlib.util.find_spec("playwright") is not None
VERSION = "1.5.2-vps"
CONTROL_HLS = "https://demo-public.gvideo.io/videos/2675_w6nGXEimHz4Z6t1j/master.m3u8"
CONTROL_BUNNY = "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8"
PIN_LOCK, JOB_LOCK = threading.Lock(), threading.RLock()
FAILURES, JOBS = [], {}
def valid_hls(raw):
    p = urlsplit(raw)
    if p.scheme != "https" or not p.hostname or p.username or p.password or ".m3u8" not in p.path.lower() or any(ord(c) < 32 for c in raw):
        raise ValueError("Invalid HLS URL")
    return raw

def tile(title, footer, action, layout="0,0,6,3", **kwargs):
    return {"layout": layout, "title": title, "titleFooter": footer, "action": action, **kwargs}

def page(headline, items, hint=""):
    return {"type": "pages", "headline": headline, "hint": hint, "flag": "sintel-live",
            "template": {"type": "default", "layout": "0,0,6,3"}, "items": items}

def protected_url(endpoint):
    return BASE + "/t/" + TOKEN + "/" + endpoint

def status_url(job_id):
    return protected_url("job-" + job_id + ".json") + "?r=" + secrets.token_hex(4)

def search_action():
    return ("content:request:interaction:"+protected_url("search.json")+
            "?input={INPUT}|default|ru|Фильмы и сериалы@https://msx.benzac.de/interaction/input.html")


def content():
    items=[
        tile("Фильмы и сериалы","По названию",search_action(),icon="search",layout="0,0,6,3"),
        tile("Доступные HLS","Открытые фильмы и личный каталог",
             "content:"+protected_url("library.json"),icon="movie",layout="6,0,6,3")
    ]
    with JOB_LOCK:
        job=next(reversed(JOBS.values()),None)
        if job is not None:
            items.append(tile("Текущая сессия",job["movie"].title,
                        "content:"+status_url(job["id"]),layout="0,3,12,2"))
    return page("Dōruwa MSX",items)


def result_page(headline,movies,note=""):
    items=[]
    for movie in movies[:100]:
        key=catalog.register(movie)
        info=" · ".join(filter(None,[movie.year,"HLS" if movie.playable else ("Сериал" if "/serial/" in movie.page else movie.info or "Фильм")]))
        item={"title":movie.title,"titleFooter":info,
              "action":"content:"+protected_url("movie-"+key+".json")}
        if movie.poster:
            item.update(image=movie.poster,imageFiller="cover")
        else:
            item["icon"]="movie"
        items.append(item)
    if not items:
        items.append({"title":"Новый поиск","icon":"search","action":search_action()})
    return {"type":"pages","headline":headline,"hint":note,
            "template":{"type":"separate","layout":"0,0,3,4"},"items":items}


def search_page(query):
    movies,note=catalog.search(query)
    return result_page("Результаты поиска",movies,note or ("Выберите фильм" if movies else "Ничего не найдено."))


def movie_page(key):
    movie=catalog.lookup(key)
    back=tile("Новый поиск","",search_action(),layout="0,6,12,2")
    if not movie:
        return page("Карточка устарела",[back])
    items=[]
    if movie.page and not movie.streams:
        items.append(tile("Выбрать сезон" if "/serial/" in movie.page else "Получить HLS","Киновод",link(key),layout="0,0,12,3"))
    elif movie.streams:
        for i,(label,_) in enumerate(movie.streams):
            items.append(tile(label,"Выбрать качество","content:"+protected_url(f"stream-{key}-{i}.json"),
                              layout=f"{4*(i%3)},{2*(i//3)},4,2"))
    else:
        return page(movie.title,[back]," · ".join(filter(None,[movie.year,movie.info,"Для просмотра добавьте разрешённый HLS в личный каталог."])))
    items.append(back)
    return page(movie.title,items," · ".join(filter(None,[movie.year,"Выберите качество" if movie.streams else movie.info])))


def stream_page(key,index):
    movie=catalog.lookup(key)
    if not movie or not 0<=index<len(movie.streams):
        return page("Поток не найден",[tile("Новый поиск","",search_action())])
    label,_=movie.streams[index]
    return page(movie.title+" — "+label,[
        tile("Воспроизвести",label,"video:resolve:"+protected_url(f"play-{key}-{index}.json"),
             layout="0,0,12,3",playerLabel=movie.title+" — "+label),
        tile("Выбрать другое качество","","content:"+protected_url("movie-"+key+".json"),layout="0,3,12,2")])


def play_stream(key,index,head=False):
    movie=catalog.lookup(key)
    if not movie or not 0<=index<len(movie.streams):
        return {"error":"Поток не найден"}
    if not head:
        print("MSX_LIBRARY_RESOLVE source="+movie.source,flush=True)
    return {"url":valid_hls(movie.streams[index][1])}

def link(key,season=0,episode=0):
    return "content:"+protected_url(f"pick-{key}-{season}-{episode}.json?r="+secrets.token_hex(4))

def worker(job):
    try:
        job["data"]=player.extract(job['movie'].page,job['season'] or None,job['episode'] or None)
        print("MSX_RESULT",job["data"][0],len(job["data"][1]),flush=True)
    except Exception as exc:
        job['error']=str(exc) if str(exc) in ('ambiguous','page','selection') else type(exc).__name__
        print("MSX_SELECTION_ERROR",job["error"],flush=True)
    finally:
        with JOB_LOCK:job.update(done=time.monotonic(),running=False)

def pick(key,season,episode,head=False):
    m=catalog.lookup(key)
    if not m or not m.page or (episode and not season) or (season and '/serial/' not in m.page):
        return page("Выберите фильм заново",[tile("Поиск","",search_action())])
    if head:return {}
    with JOB_LOCK:
        for j in JOBS.values():
            if j["running"]:return progress(j["id"])
        while len(JOBS)>=24:del JOBS[next(iter(JOBS))]
        ident=secrets.token_urlsafe(16)
        j=dict(movie=m,key=key,season=season,episode=episode,id=ident,running=True)
        JOBS[ident]=j
        threading.Thread(target=worker,args=(j,),daemon=True).start()
    return progress(ident)

def progress(ident):
    with JOB_LOCK:j=JOBS.get(ident,{}).copy()
    if not j:return page("Сессия истекла",[tile("Поиск","",search_action())])
    title=j["movie"].title
    key,s,e=j['key'],j['season'],j['episode']
    if s:title+=f" · Сезон {s}"
    if e:title+=f" · Серия {e}"
    if j["running"]:
        return page(title,[tile("Проверить готовность","Обновить статус","replace:content:sintel-live:"+status_url(ident))],"Открываем плеер на VPS")
    retry=tile("Повторить","",link(key,s,e))
    if 'error' in j:
        return page(title,[retry],{"ambiguous":"Несколько потоков. Выбрать однозначно не удалось.","selection":"Плеер не показал список или HLS.","page":"Страница недоступна."}.get(j['error'],"Ошибка плеера · "+j['error']))
    kind,values=j['data']
    if kind=='streams':
        if time.monotonic()-j['done']>100:return page(title,[retry],"Обновите ссылку")
        items=[{"title":v[0],"action":"content:"+protected_url(f"select-{ident}-{i}.json")} for i,v in enumerate(values)]
        hint="Выберите качество"
    else:
        seasons=kind=='seasons'
        items=[{"title":("Сезон " if seasons else "Серия ")+str(n),
                "action":link(key,n,0) if seasons else link(key,s,n)} for n in values]
        hint="Выберите сезон" if seasons else "Выберите серию"
    return {"type":"pages","headline":title,"hint":hint,"template":{"type":"default","layout":"0,0,4,2"},"items":items}

def output(op,ident,index,head):
    with JOB_LOCK:
        j=JOBS.get(ident)
        if not j or j['running'] or j.get('data',(None,))[0]!='streams' or index>=len(j['data'][1]):return None
        label,url,playlist=j['data'][1][index]
        if op=='single':return playlist if index in j.get('selected',set()) else None
        if time.monotonic()-j['done']>100:
            return progress(ident) if op=='select' else {"error":"Обновите ссылку"}
        if op=='select':
            return page(j['movie'].title+" · "+label,[
              tile("Воспроизвести",label,"video:resolve:"+protected_url(f"resolve-{ident}-{index}.json"),layout="0,0,12,3"),
              tile("Сменить качество","","content:"+status_url(ident),layout="0,3,12,2")])
        if not head:j.setdefault('selected',set()).add(index)
        return {"url":protected_url(f"single-{ident}-{index}.m3u8") if playlist else url}


def input_result(message):
    return {"headline": "Dōruwa MSX — тест", "hint": message,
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
    return {"type": "pages", "headline": "Dōruwa MSX • " + VERSION,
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
        if path == "/healthz":
            return self.reply({"status":"ok", "mode":"catalog-hls-test", "version":VERSION,
                "active":time.time()<EXPIRY, "browser_key_configured":KEY_READY, "playwright_installed":CLIENT_READY,
                "github_bridge":False, "search":True}, head=head)
        if path in ("/", "/msx/start.json", "/msx/entry.json", "/msx/unlock"):
            if time.time() >= EXPIRY:
                return self.reply({"error":"Test expired"}, 410, head)
            if path in ("/", "/msx/start.json"):
                return self.reply({"name":"Dōruwa MSX • VPS NL", "version":VERSION,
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
        if action=="last.json" and self.headers.get("Host")=="127.0.0.1:18080" and self.headers.get("X-Local-View")=="1":
            with JOB_LOCK:
                j=next(reversed(JOBS.values()),None)
                if j and not j["running"] and j.get("data",(None,))[0]=="streams" and time.monotonic()-j["done"]<100:
                    return self.reply({"title":j["movie"].title,"season":j["season"],"episode":j["episode"],
                        "links":[{"quality":v[0],"url":v[1]} for v in j["data"][1]]},head=head)
                return self.reply({"error":"Нет свежих ссылок"},head=head)
        if action == "start.json":
            return self.reply({"name":"Dōruwa MSX • VPS NL", "version":VERSION,
                               "parameter":"content:" + protected_url("content.json")}, head=head)
        if action == "content.json":
            return self.reply(content(), head=head)
        if action == "search.json":
            return self.reply(result_page("Поиск",[]) if head else search_page(parse_qs(url.query).get("input",[""])[0]),head=head)
        if action == "library.json":
            return self.reply(result_page("Доступные HLS",catalog.local_library()),head=head)
        match = re.fullmatch(r"movie-([A-Za-z0-9_-]{22})\.json",action)
        if match:
            return self.reply(movie_page(match[1]),head=head)
        match = re.fullmatch(r"stream-([A-Za-z0-9_-]{22})-([0-7])\.json",action)
        if match:
            return self.reply(stream_page(match[1],int(match[2])),head=head)
        match = re.fullmatch(r"play-([A-Za-z0-9_-]{22})-([0-7])\.json",action)
        if match:
            return self.reply(play_stream(match[1],int(match[2]),head),head=head)
        match=re.fullmatch(r"pick-([\w-]{22})-(\d{1,5})-(\d{1,5})\.json",action)
        if match:return self.reply(pick(match[1],int(match[2]),int(match[3]),head),head=head)
        match=re.fullmatch(r"job-([\w-]{22})\.json",action)
        if match:return self.reply(progress(match[1]),head=head)
        match=re.fullmatch(r"(select|resolve|single)-([\w-]{22})-(\d{1,2})\.(json|m3u8)",action)
        if match and (match[1]=="single")== (match[4]=="m3u8"):
            value=output(match[1],match[2],int(match[3]),head)
            if value is None:return self.reply({"error":"Ссылка недоступна"},410,head)
            return self.reply(value,head=head,mime="application/vnd.apple.mpegurl" if match[1]=="single" else "application/json; charset=utf-8")
        return self.reply({"error":"Not found"},404,head)
    def do_GET(self):
        self.handle_get()
    def do_POST(self):
        return self.reply({"error":"Not found"},404)
    def do_HEAD(self):
        self.handle_get(head=True)
    def do_OPTIONS(self):
        return self.reply({}, 200, True)

if __name__ == "__main__":
    print("MSX catalog test " + VERSION + " (quality selection, one-variant Master, no relay)", flush=True)
    print("RUNTIME Python=" + sys.version.split()[0] + " Playwright=" +
          (version("playwright") if CLIENT_READY else "missing"), flush=True)
    ThreadingHTTPServer(("127.0.0.1", int(os.environ.get("PORT", "18080"))), Handler).serve_forever()

END_msx_app_py
cat > "$STAGE/catalog.py" <<'END_catalog_py'
"""Read-only title discovery. Playback eligibility is separate from site metadata."""
from __future__ import annotations
from dataclasses import dataclass, field
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import urljoin, urlsplit, urlencode
from urllib.request import build_opener, HTTPRedirectHandler, Request
import json
import re
import threading
import time
import secrets
import unicodedata

SITE = "https://kinovod.xyz"
SINTEL_PATH = "/film/315790-sintel"
MAX_HTML = 2 * 1024 * 1024
HOSTS = {"www.kinovod.xyz", "kinovod.xyz"}
LIBRARY_PATH = Path(__file__).with_name("catalog.json")

def norm(value):
    return " ".join(unicodedata.normalize("NFKC", value).casefold().replace("ё","е").split())

def clean(value, size=120):
    return re.sub(r"\s+", " ", str(value or "")).strip()[:size].replace("{","(").replace("}",")")

def https_url(value):
    if not isinstance(value, str) or not 1 <= len(value) <= 8192:
        return None
    if any(ord(c)<33 or ord(c)==127 for c in value) or any(c in value for c in '\\<>"'):
        return None
    try:
        p = urlsplit(value)
        if p.scheme != "https" or not p.hostname or p.username or p.password or p.fragment:
            return None
        if p.port not in (None,443) and not 1 <= p.port <= 65535:
            return None
        return value
    except ValueError:
        return None

def site_url(value):
    u = https_url(value)
    if not u:
        return None
    p = urlsplit(u)
    return u if p.hostname in HOSTS and p.port in (None,443) else None

def film_url(href):
    if not isinstance(href,str):
        return None
    u=site_url(urljoin(SITE+"/",href))
    if not u:
        return None
    p=urlsplit(u)
    if not re.fullmatch(r"/(?:film|serial)/\d+-[\w-]+/?",p.path) or p.query:
        return None
    return SITE+p.path.rstrip("/")

@dataclass
class Movie:
    title: str
    year: str = ""
    info: str = ""
    poster: str = ""
    page: str = ""
    source: str = "metadata"
    streams: tuple = ()
    aliases: tuple = ()

    @property
    def playable(self):
        return self.source == "sintel" or bool(self.streams)

BUILTINS = (
    Movie("Синтел","2010","Открытый фильм",page=SITE+SINTEL_PATH,source="sintel",aliases=("Sintel",)),
    Movie("Большой Бак Банни","2008","Контрольный HLS",source="demo",
          streams=(("Авто","https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8"),),
          aliases=("Big Buck Bunny","Большой заяц Баки","Бак Банни")),
)

class Cards(HTMLParser):
    """Parse the site's li.item/.title a metadata; never inspect a player."""
    VOID = {"area","base","br","col","embed","hr","img","input","link","meta","param","source","track","wbr"}
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.stack=[]
        self.current=None
        self.depth=None
        self.items=[]
        self.seen=set()
    def has(self,cl):
        return any(cl in classes for _,classes in self.stack)
    def handle_starttag(self,tag,attrs):
        attrs=dict(attrs);classes=set((attrs.get("class") or "").split())
        if tag=="li" and "item" in classes and self.current is None:
            self.current={"title":[],"year":[],"quality":[],"rating":[]}
            self.depth=len(self.stack)
        if tag not in self.VOID:
            self.stack.append((tag,classes))
        if self.current is None:
            return
        if tag=="a" and self.has("title"):
            href=film_url(attrs.get("href"))
            if href and not self.current.get("page"):
                self.current["page"]=href
        if tag=="img" and self.has("poster"):
            for k in ("data-src","src"):
                src=attrs.get(k)
                if src:
                    url=https_url(urljoin(SITE+"/",src))
                    if url:
                        self.current["poster"]=url;break
    def handle_startendtag(self,tag,attrs):
        self.handle_starttag(tag,attrs)
        if tag not in self.VOID:
            self.handle_endtag(tag)
    def handle_data(self,data):
        if self.current is None or any(t in ("script","style") for t,_ in self.stack):
            return
        for key in ("title","year","quality","rating"):
            if self.has(key) or key=="quality" and self.has("q"):
                if sum(len(x) for x in self.current[key])<300:
                    self.current[key].append(data)
                break
    def handle_endtag(self,tag):
        idx=next((i for i in range(len(self.stack)-1,-1,-1) if self.stack[i][0]==tag),None)
        if idx is None:
            return
        if self.current is not None and idx<=self.depth:
            d=self.current;self.current=None;self.depth=None
            title=clean("".join(d["title"]))
            page=d.get("page")
            if title and page and page not in self.seen and len(self.items)<40:
                self.seen.add(page)
                source="sintel" if page==SITE+SINTEL_PATH else "metadata"
                year=clean("".join(d["year"]),12)
                info=" · ".join(filter(None,[clean("".join(d["quality"]),25),clean("".join(d["rating"]),20)]))
                self.items.append(Movie(title,year,info,d.get("poster",""),page,source))
        del self.stack[idx:]

class SameSiteRedirect(HTTPRedirectHandler):
    max_redirections=3
    max_repeats=1
    def redirect_request(self,req,fp,code,msg,headers,newurl):
        if not site_url(newurl):
            raise ValueError("Unexpected search redirect")
        return super().redirect_request(req,fp,code,msg,headers,newurl)

def remote_search(query,diagnostic=False):
    url=SITE+"/search?"+urlencode({"query":query})
    req=Request(url,headers={"User-Agent":"Mozilla/5.0","Accept":"text/html"})
    with build_opener(SameSiteRedirect()).open(req,timeout=8) as response:
        if diagnostic: print("KINOVOD_FINAL_HOST="+str(urlsplit(response.geturl()).hostname),flush=True)
        if not site_url(response.geturl()):
            raise ValueError("Unexpected search source")
        if "html" not in response.headers.get("Content-Type","").lower():
            raise ValueError("Unexpected search content")
        raw=response.read(MAX_HTML+1)
        if len(raw)>MAX_HTML:
            raise ValueError("Search response too large")
        parser=Cards();parser.feed(raw.decode(response.headers.get_content_charset() or "utf-8",errors="replace"));parser.close()
        return parser.items

def local_library(path=LIBRARY_PATH):
    result=list(BUILTINS)
    try:
        if not path.is_file() or path.stat().st_size>256*1024:
            return result
        data=json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(data,list):
            return result
        for row in data[:100]:
            if not isinstance(row,dict):
                continue
            title=clean(row.get("title"))
            if not title:
                continue
            streams=[]
            raw=row.get("qualities")
            if isinstance(raw,list):
                for q in raw[:8]:
                    if isinstance(q,dict):
                        u=https_url(q.get("hls"));l=clean(q.get("label"),35)
                        if u and l and ".m3u8" in urlsplit(u).path.lower():
                            streams.append((l,u))
            else:
                u=https_url(row.get("hls"))
                if u and ".m3u8" in urlsplit(u).path.lower():
                    streams.append(("Авто",u))
            if not streams:
                continue
            aliases=row.get("aliases",[])
            result.append(Movie(title,clean(row.get("year"),12),"Личный каталог",
                https_url(row.get("poster")) or "",source="library",streams=tuple(streams),
                aliases=tuple(clean(x) for x in aliases[:10] if isinstance(x,str)) if isinstance(aliases,list) else ()))
    except (OSError,ValueError,TypeError):
        print("CATALOG_LOCAL_INVALID",flush=True)
    return result

LOCK=threading.RLock()
NETWORK_LOCK=threading.Lock()
MOVIES={}
SEARCH_CACHE={}

def register(movie):
    with LOCK:
        now=time.monotonic()
        for key,(when,_) in list(MOVIES.items()):
            if now-when>900:
                del MOVIES[key]
        matching=next((key for key,(_,old) in MOVIES.items() if old==movie),None)
        if matching:
            MOVIES[matching]=(now,movie);return matching
        while len(MOVIES)>=128:
            del MOVIES[next(iter(MOVIES))]
        key=secrets.token_urlsafe(16)
        MOVIES[key]=(now,movie)
        return key

def lookup(key):
    with LOCK:
        entry=MOVIES.get(key)
        return entry[1] if entry and time.monotonic()-entry[0]<=900 else None

def search(query):
    query=clean(query,80)
    if len(query)<2:
        return [],"Введите хотя бы два символа."
    local=[m for m in local_library() if any(norm(query) in norm(x) for x in (m.title,*m.aliases))]
    # Do not let repeated requests from the on-screen keyboard open many connections.
    cache_key=norm(query)
    note=""
    with LOCK:
        cached=SEARCH_CACHE.get(cache_key)
    if cached and time.monotonic()-cached[0]<90:
        remote=cached[1]
    elif NETWORK_LOCK.acquire(blocking=False):
        try:
            remote=remote_search(query)
            with LOCK:
                while len(SEARCH_CACHE)>=32:
                    del SEARCH_CACHE[next(iter(SEARCH_CACHE))]
                SEARCH_CACHE[cache_key]=(time.monotonic(),remote)
        except Exception as exc:
            remote=[]
            note="Поиск Киновода временно недоступен."
            print("CATALOG_SEARCH_ERROR "+type(exc).__name__,flush=True)
        finally:
            NETWORK_LOCK.release()
    else:
        remote=[]
        note="Поиск занят, попробуйте ещё раз."
    # Prefer immediately usable local entries and deduplicate matching titles.
    combined=[]
    for movie in local+remote:
        duplicate=next((i for i,x in enumerate(combined) if
                        (movie.page and x.page==movie.page) or
                        (norm(movie.title)==norm(x.title) and (movie.year==x.year or not movie.year or not x.year))),None)
        if duplicate is None:
            combined.append(movie)
        elif movie.poster and not combined[duplicate].poster:
            old=combined[duplicate]
            combined[duplicate]=Movie(old.title,old.year or movie.year,old.info or movie.info,movie.poster,
                 old.page or movie.page,old.source,old.streams,old.aliases)
    return combined[:10],note

END_catalog_py
cat > "$STAGE/player.py" <<'END_player_py'
"""One isolated player page per selection. Never persist signed media URLs."""
import re,time,ipaddress,socket
from urllib.parse import urlsplit,urljoin
from types import SimpleNamespace
import catalog
from vps_probe import parse_manifest,quality_master,local_chrome_context,click_exact

def public(url):
    if not catalog.https_url(url): return False
    host=urlsplit(url).hostname
    try:
        return all(ipaddress.ip_address(x[4][0]).is_global for x in socket.getaddrinfo(host,443,type=socket.SOCK_STREAM))
    except OSError: return False

def choices(url,raw):
    if len(raw)>1048576 or not catalog.https_url(url): return []
    data=raw.decode('utf-8-sig','replace').strip()
    if not data.startswith('#EXTM3U') or re.search(r'^#EXT-X-(?:SESSION-)?KEY:',data,re.M):return []
    master=parse_manifest(url,raw)
    if master and master.kind=='master':
        result=[("Авто",url,None)]
        for uri,entry in master.entries:
            if not catalog.https_url(uri):continue
            q=quality_master(master,entry,SimpleNamespace(url=uri,seconds=0))
            if q:
                label=(str(q['height'])+'p · ' if q['height'] else '')+f"{q['bandwidth']/1e6:.1f} Мбит/с"
                result.append((label,uri,q['playlist']))
        return result[:16]
    if '#EXT-X-ENDLIST' in data and '#EXTINF:' in data and '#EXT-X-TARGETDURATION:' in data:
        if sum(float(x) for x in re.findall(r'^#EXTINF:([0-9.]+)',data,re.M))>=90:
            return [('Исходное качество',url,None)]
    return []

def blocks(frame,kind):
    pattern=r'^(?:(\d+)\s*'+kind+'|'+kind+r'\s*(\d+))(?:$|\s*[-–—:.]\s*[^\n]*)$'
    loc=frame.locator('pjsdiv[fid]:visible')
    result={}
    for i,title in enumerate(loc.all_inner_texts()):
        m=re.fullmatch(pattern,title.strip(),re.I)
        if m:result[int(m[1] or m[2])]=loc.nth(i)
    return result

def scan(ctx,url,season=None,episode=None,timeout=40):
    if not url or catalog.film_url(url)!=url:raise ValueError('page')
    serial='/serial/' in url
    page=ctx.new_page()
    page.set_default_timeout(2500)
    started=time.monotonic()
    known={}
    def guard(route):
        u=route.request.url
        host=urlsplit(u).netloc
        if host not in known:known[host]=public(u)
        if known[host] and catalog.https_url(u):route.continue_()
        else:route.abort()
    ctx.route('**/*',guard)
    ctx.on('page',lambda p:p.close() if p!=page else None)
    pending=[]; accepted=set(); found={}; armed=not serial
    def request(r):
        if armed and '.m3u8' in urlsplit(r.url).path.lower():accepted.add(r)
    def finished(r):
        if r in accepted and len(pending)<32:pending.append(r)
    page.on('request',request)
    page.on('requestfinished',finished)
    resp=page.goto(url,wait_until='domcontentloaded',timeout=20000)
    if not resp or not resp.ok or catalog.film_url(page.url)!=url:raise RuntimeError('page')
    selected=False;watch=False;last_play=0;first=None; fallback=False
    while time.monotonic()-started<timeout:
        page.wait_for_timeout(250)
        if not watch:watch=click_exact(page.main_frame,('Смотреть','СМОТРЕТЬ'))
        for frame in page.frames:
            if frame.is_detached():continue
            if serial and not armed:
                if not selected:
                    rows=blocks(frame,'сезон')
                    if rows and season is None:return ('seasons',sorted(rows))
                    if season in rows:
                        rows[season].click()
                        selected_frame=frame
                        selected=True
                        page.wait_for_timeout(600)
                        break
                elif frame==selected_frame:
                    rows=blocks(frame,'серия')
                    if rows and episode is None:return ('episodes',sorted(rows))
                    if episode in rows:
                        armed=True
                        rows[episode].click()
                        last_play=0
                        break
        if not armed:continue
        while pending:
            r=pending.pop()
            try:
                response=r.response()
                if not response or not response.ok:continue
                if int(response.headers.get('content-length','0'))>1048576:continue
                opts=choices(response.url,response.body())
                if opts:
                    found[response.url]=opts
                    if first is None:first=time.monotonic()
            except Exception as exc:
                print("MANIFEST_READ_ERROR="+type(exc).__name__,flush=True)
                continue
        if first and time.monotonic()-first>1.8:
            masters=[x for x in found.values() if x[0][0]=='Авто']
            candidates=masters or list(found.values())
            if len(candidates)!=1:raise RuntimeError('ambiguous')
            return ('streams',candidates[0])
        if not found and time.monotonic()-last_play>4:
            last_play=time.monotonic()
            for f in page.frames:
                if click_exact(f,('Play','Воспроизвести','Play video')):break
                btn=f.locator('.vjs-big-play-button:visible,.plyr__control--overlaid:visible,button[aria-label="Play"]:visible,video[controls]:visible')
                if btn.count()==1:
                    try:btn.click(timeout=900);break
                    except Exception:pass
        if not serial and not fallback and not found and time.monotonic()-started>6:
            # Static fallback for literal iframe manifests, never for a different episode.
            fallback=True
            for f in page.frames:
                if f==page.main_frame or f.is_detached():continue
                html=f.content().replace(r'\/','/')
                links={urljoin(f.url,x) for x in re.findall(r"""["']([^"'<>\s]+?\.m3u8(?:\?[^"'<>\s]*)?)["']""",html,re.I)}
                if len(links)==1:
                    target=links.pop()
                    if public(target):
                        try:f.evaluate("url=>fetch(url,{signal:AbortSignal.timeout(3500)}).then(r=>r.text()).catch(()=>null)",target)
                        except Exception:pass
    print("PLAYER_TIMEOUT", "armed="+str(armed), "season_selected="+str(selected), "requests="+str(len(accepted)), "found="+str(len(found)),flush=True)
    raise TimeoutError('selection')

def extract(*args):
    with local_chrome_context() as ctx:return scan(ctx,*args)

END_player_py
cat > "$STAGE/test_flow.py" <<'END_test_flow_py'
import os,time,unittest,json
os.environ.update(MSX_TEST_TOKEN="synthetic-local-only-12345",MSX_TEST_PIN="12345678",MSX_TEST_EXPIRES_AT="9999999999")
import msx_app as app,player,catalog
from unittest.mock import patch
from playwright.sync_api import sync_playwright
from urllib.parse import urlsplit
SERIAL=catalog.SITE+'/serial/6590-test'
FILM=catalog.SITE+'/film/888-test'
MASTER='#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720\n720.m3u8?key=a%2Bb\n'
class Tests(unittest.TestCase):
 def test_browser(self):
    def inspect_fixture(page):
        page.on("pageerror",lambda e: print("FIXTURE_JS_ERROR",str(e)[:160],flush=True))
        page.on("requestfailed",lambda req: print("FIXTURE_REQUEST_FAILED",urlsplit(req.url).path,flush=True))
    def fixture(route):
        path=urlsplit(route.request.url).path
        if path in ('/film/888-test','/serial/6590-test'):
            return route.fulfill(content_type='text/html; charset=utf-8',body='<!doctype html><meta charset="utf-8"><iframe src="/embed'+path+'"></iframe>')
        if path.startswith('/embed/'):
            body="""<!doctype html><meta charset="utf-8"><style>pjsdiv{display:block}</style><div id="list"></div>
            <script>
            const panel=document.getElementById("list")
            function manifest(n){fetch('/'+n+'/master.m3u8?token=abc').then(r=>r.text())}
            function render(label,select){
                panel.replaceChildren()
                for(const i of [1,2]){
                    const row=document.createElement("pjsdiv")
                    row.setAttribute("fid",String(i))
                    row.textContent=i+" "+label
                    row.addEventListener("click",()=>select(i))
                    panel.appendChild(row)
                }
            }
            render("сезон",n=>{manifest("wrong"); render("серия",i=>manifest(n*10+i))})
            manifest("initial")
            </script>"""
            return route.fulfill(content_type='text/html; charset=utf-8',body=body)
        if path.endswith('.m3u8'):return route.fulfill(content_type='application/vnd.apple.mpegurl',body=MASTER)
        route.abort()
    with sync_playwright() as pw:
        browser=pw.chromium.launch(executable_path='/usr/bin/chromium',headless=True,chromium_sandbox=True)
        for args,expect in [((SERIAL,),('seasons',[1,2])),((SERIAL,2),('episodes',[1,2])),((SERIAL,2,1),'21'),((FILM,),'initial')]:
            name={1:"seasons" if args[0]==SERIAL else "film",2:"episodes",3:"episode_hls"}[len(args)]
            print("SELFTEST_START="+name,flush=True)
            with browser.new_context(service_workers="block") as ctx:
                ctx.on("page",inspect_fixture)
                orig=ctx.route
                with patch.object(ctx,'route',side_effect=lambda pat,cb:orig(pat,fixture)):
                    try:
                        r=player.scan(ctx,*args,timeout=12)
                    except Exception:
                        for pg in ctx.pages:
                            for f in pg.frames:
                                try:
                                    print("FIXTURE_FRAME",urlsplit(f.url).path,f.evaluate("document.characterSet"),f.locator("pjsdiv[fid]").all_inner_texts(),flush=True)
                                except Exception:pass
                        raise
                    if isinstance(expect,tuple):self.assertEqual(r,expect)
                    else:self.assertEqual(r[1][0][1],catalog.SITE+'/'+expect+'/master.m3u8?token=abc')
            print("SELFTEST_OK="+name,flush=True)
        browser.close()
 def test_menu(self):
    m=catalog.Movie('Сериал',page=SERIAL)
    k=catalog.register(m)
    with patch.object(player,'extract',return_value=('streams',player.choices('https://example.test/a/master.m3u8?x=1',MASTER.encode()))):
        app.pick(k,2,1)
        j=next(reversed(app.JOBS.values()))
        for i in range(50):
            if not j['running']:break
            time.sleep(.01)
        id=j['id']
        self.assertIn('Серия 1',app.progress(id)['headline'])
        self.assertEqual(len(app.progress(id)['items']),2)
        self.assertIn('video:resolve:',app.output('select',id,1,False)['items'][0]['action'])
        self.assertTrue(app.output('resolve',id,0,False)['url'].endswith('?x=1'))
        self.assertIn('single-',app.output('resolve',id,1,False)['url'])
        self.assertIn('720.m3u8?key=a%2Bb',app.output('single',id,1,False))

END_test_flow_py
"$ROOT/venv/bin/python" -m py_compile "$STAGE/player.py" "$STAGE/vps_probe.py" "$STAGE/catalog.py" "$STAGE/msx_app.py"
echo "=== KINOVOD PREFLIGHT ==="
chmod 0755 "$STAGE"
(cd "$STAGE" && runuser -u "$ACCOUNT" -- env PYTHONDONTWRITEBYTECODE=1 "$ROOT/venv/bin/python" - <<'CHECK'
import catalog
print("KINOVOD_BASE="+catalog.SITE,flush=True)
try:
    items=catalog.remote_search("Синтел",diagnostic=True)
except Exception as exc:
    raise SystemExit("KINOVOD_SEARCH_ERROR="+type(exc).__name__+" "+str(getattr(exc,"code","")))
print("KINOVOD_SEARCH_RESULTS="+str(len(items)),flush=True)
if not items:raise SystemExit("No film cards found. Existing service unchanged.")
CHECK
)
echo "=== OFFLINE PLAYER TEST ==="
chmod 0755 "$STAGE"
chmod 0644 "$STAGE"/*.py
(cd "$STAGE" && runuser -u "$ACCOUNT" -- env HOME="$HOMEDIR" PYTHONDONTWRITEBYTECODE=1 "$ROOT/venv/bin/python" -m unittest -q test_flow)
chmod 0700 "$STAGE"
echo "PLAYER_SELFTEST=OK"
# Test configuration only. Keep the existing voice/VPN listeners untouched.
if [ -e "$NGINX" ]; then
    cp -a "$NGINX" "$STAGE/nginx.old"
fi
cat >"$NGINX" <<'NGINX_TEST'
server {
    listen 9444 ssl;
    server_name 48.102.12.23;
    ssl_certificate /etc/letsencrypt/live/48.102.12.23/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/48.102.12.23/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    access_log off;
    error_log /var/log/nginx/doruwa-sintel-test-error.log crit;
    location = /msx/start.json {
        proxy_pass http://127.0.0.1:18080/msx/start.json;
    }
    location /sintel-test/ {
        proxy_set_header X-Local-View "";
        proxy_read_timeout 20s;
        proxy_pass http://127.0.0.1:18080/;
    }
    location / { return 404; }
}
NGINX_TEST
if ! nginx -t; then
    if [ -f "$STAGE/nginx.old" ]; then cp -a "$STAGE/nginx.old" "$NGINX"; else rm -f "$NGINX"; fi
    echo "Nginx test failed; test configuration restored"
    exit 1
fi
systemctl reload nginx
if ! nginx -T 2>/dev/null | grep -E 'listen[[:space:]]+9444 ssl;' >/dev/null; then
    echo "Test configuration is not active"
    exit 1
fi
systemctl stop "$UNIT" 2>/dev/null || true
for n in $(seq 1 12); do
    if ! systemctl show "$UNIT" -p LoadState --value | grep -qx loaded; then break; fi
    sleep 1
done
if ss -H -ltn 'sport = :18080' | grep -q .; then
    echo "Port 18080 is occupied; not starting another test"
    exit 1
fi
install -m 0644 "$STAGE/player.py" "$STAGE/vps_probe.py" "$STAGE/catalog.py" "$STAGE/msx_app.py" "$ROOT/"
if [ ! -e "$ROOT/catalog.json" ]; then
    printf '[]\n' >"$STAGE/catalog.json"
    install -m 0640 -o root -g "$ACCOUNT" "$STAGE/catalog.json" "$ROOT/catalog.json"
fi
# Regenerate test-only credentials; no credential printed in installer output.
(umask 077; python3 - <<'DORUWA_ENV' > "$CONF"
import secrets,time
print("MSX_TEST_TOKEN="+secrets.token_urlsafe(32))
print("MSX_TEST_PIN="+str(secrets.randbelow(10**8)).zfill(8))
print("MSX_TEST_EXPIRES_AT="+str(int(time.time())+7200))
print("RENDER_EXTERNAL_URL=https://48.102.12.23:9444/sintel-test")
print("PORT=18080")
DORUWA_ENV
)
chmod 0600 "$CONF"
systemctl reset-failed "$UNIT" 2>/dev/null || true
systemd-run --quiet --collect --unit="$UNIT" \
  --property="User=$ACCOUNT" --property="Group=$ACCOUNT" \
  --property="WorkingDirectory=$ROOT" --property="EnvironmentFile=$CONF" \
  --property=MemoryHigh=850M --property=MemoryMax=1100M \
  --property=TasksMax=256 --property=RuntimeMaxSec=7200 --property=TimeoutStopSec=10 \
  --setenv="HOME=$HOMEDIR" --setenv="PYTHONDONTWRITEBYTECODE=1" \
  "$ROOT/venv/bin/python" -u "$ROOT/msx_app.py"
echo "=== LOCAL HEALTH ==="
for n in 1 2 3 4 5; do
    if curl -fsS --max-time 2 http://127.0.0.1:18080/healthz 2>/dev/null; then echo; break; fi
    sleep 1
done
curl -fsS --max-time 3 http://127.0.0.1:18080/healthz >/dev/null
echo "=== MSX TLS ENTRY ==="
curl -fsS --max-time 5 --connect-to 48.102.12.23:9444:127.0.0.1:9444 https://48.102.12.23:9444/msx/start.json
echo
# New exposure is IPv4, test port only, with an automatic two-hour expiry.
if ! nft list set inet vps_filter sintel_test_ports >/dev/null 2>&1; then
    nft add set inet vps_filter sintel_test_ports '{ type inet_service; flags timeout; }'
fi
if ! nft list chain inet vps_filter input | grep -F 'meta nfproto ipv4 tcp dport @sintel_test_ports accept' >/dev/null; then
    nft insert rule inet vps_filter input meta nfproto ipv4 tcp dport @sintel_test_ports accept
fi
if nft get element inet vps_filter sintel_test_ports '{ 9444 }' >/dev/null 2>&1; then
    nft delete element inet vps_filter sintel_test_ports '{ 9444 }'
fi
nft add element inet vps_filter sintel_test_ports '{ 9444 timeout 2h }'
cat > /root/doruwa-msx-links.py <<'LINKS'
import json,urllib.request
from pathlib import Path
conf=dict(x.split('=',1) for x in Path('/run/doruwa-sintel-msx-test.env').read_text().splitlines())
req=urllib.request.Request('http://127.0.0.1:18080/t/'+conf['MSX_TEST_TOKEN']+'/last.json',headers={'X-Local-View':'1'})
with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req,timeout=3) as r:
    print(json.dumps(json.load(r),ensure_ascii=False,indent=2))
LINKS
chmod 0600 /root/doruwa-msx-links.py
echo "=== READY ===" 
echo "MSX: 48.102.12.23:9444 (HTTPS)"
echo "PIN: run grep '^MSX_TEST_PIN=' $CONF privately. Do not send PIN in chat."
echo "Temporary test expires in two hours; no HLS capture or video playback started."

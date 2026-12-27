#!/bin/bash
set -Eeuo pipefail
umask 077
[ "$(id -u)" = 0 ]
host=${1:?Pass VPS IPv4}
python3 -c 'import ipaddress,sys;ipaddress.IPv4Address(sys.argv[1])' "$host"
root=/opt/doruwa-msx
old=/opt/doruwa-sintel-vps-test
py=$old/venv/bin/python
account=doruwa-sintel-test
ng=/etc/nginx/conf.d/doruwa-sintel-test.conf
unit=/etc/systemd/system/doruwa-msx.service
conf=/etc/doruwa-msx/access.env
[ -x "$py" ] && [ -x /usr/bin/chromium ] && id "$account" >/dev/null || { echo MISSING_RUNTIME; exit 1; }
[ -f "/etc/letsencrypt/live/$host/fullchain.pem" ] || { echo NO_TLS_CERT;exit 1; }
nginx -t
nft list chain inet vps_filter input >/dev/null
if [ -f "$ng" ]; then
    grep -Eq '127.0.0.1:1808[01]/' "$ng" && grep -q 'listen 9444 ssl' "$ng" || { echo UNKNOWN_NGINX;exit 1; }
elif ss -H -ltn 'sport = :9444' | grep -q .; then echo PORT_9444_BUSY;exit 1;fi
if ! systemctl is-active --quiet doruwa-msx && ss -H -ltn 'sport = :18081' | grep -q .; then echo PORT_18081_BUSY;exit 1;fi
install -d -m 755 "$root" "$root/releases"
install -d -m 700 /etc/doruwa-msx
stage=$(mktemp -d "$root/releases/r.XXXXXXXX")
chmod 755 "$stage"
cat > "$stage/msx_app.py" <<'END_FILE'
"""MSX search and HLS service; no interactive login."""
import hmac
import hashlib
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
TOKEN = os.environ.get("MSX_TOKEN", "")
BASE = os.environ.get("MSX_BASE", "http://127.0.0.1:10000").rstrip("/")
if len(TOKEN) < 20:
    raise SystemExit("Missing access configuration")
KEY_READY = True
CLIENT_READY = importlib.util.find_spec("playwright") is not None
VERSION = "2.0.5"
CONTROL_HLS = "https://demo-public.gvideo.io/videos/2675_w6nGXEimHz4Z6t1j/master.m3u8"
CONTROL_BUNNY = "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8"
JOB_LOCK = threading.RLock()
JOBS = {}
def valid_hls(raw):
    p = urlsplit(raw)
    if p.scheme != "https" or not p.hostname or p.username or p.password or ".m3u8" not in p.path.lower() or any(ord(c) < 32 for c in raw):
        raise ValueError("Invalid HLS URL")
    return raw

def tile(title, footer, action, layout="0,0,6,3", **kwargs):
    return {"layout": layout, "title": title, "titleFooter": footer, "action": action, **kwargs}

def page(headline, items, hint=""):
    return {"type": "pages", "headline": headline, "hint": hint, "flag": "doruwa",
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
        tile("Воспроизвести",label,"video:"+movie.streams[index][1],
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
    def stage(name):
        job['stage']=name
        print("MSX_STAGE",name,flush=True)
    try:
        result=player.extract(job['movie'].page,job['season'] or None,job['episode'] or None,stage=stage)
        copies=result[2] if len(result)>2 else {}
        aliases={url:hashlib.sha256(url.encode()).hexdigest()[:24] for url in copies}
        with JOB_LOCK:
            job["data"]=result[:2]
            job["aliases"]=aliases
            job["copies"]={aliases[url]:body for url,body in copies.items()}
        print("MSX_RESULT",job["data"][0],len(job["data"][1]),"cached_indexes="+str(len(copies)),flush=True)
    except Exception as exc:
        job['error']=str(exc) if str(exc) in ('ambiguous','page','selection','index_auth','index_missing','source_auth') else type(exc).__name__
        print("MSX_SELECTION_ERROR",job["error"],flush=True)
    finally:
        with JOB_LOCK:job.update(done=time.monotonic(),running=False)
        job["event"].set()

def pick(key,season,episode,head=False):
    m=catalog.lookup(key)
    if not m or not m.page or (episode and not season) or (season and '/serial/' not in m.page):
        return page("Выберите фильм заново",[tile("Поиск","",search_action())])
    if head:return {}
    with JOB_LOCK:
        for j in JOBS.values():
            if j["running"]:
                if (key,season,episode)==(j["key"],j["season"],j["episode"]):return progress(j["id"])
                return page("Уже загружается другой фильм",[tile("Повторить","",link(key,season,episode))])
        while len(JOBS)>=12:del JOBS[next(iter(JOBS))]
        ident=secrets.token_urlsafe(16)
        j=dict(movie=m,key=key,season=season,episode=episode,id=ident,running=True,event=threading.Event(),stage="Запуск Chromium",started=time.monotonic())
        JOBS[ident]=j
        threading.Thread(target=worker,args=(j,),daemon=True).start()
    return wait_status(ident)

def wait_status(ident):
    with JOB_LOCK:j=JOBS.get(ident)
    if j:
        j['event'].wait(5)
        print("MSX_STATUS", "waiting" if j['running'] else j.get("data",("failed",))[0],flush=True)
    return progress(ident)

def progress(ident):
    with JOB_LOCK:j=JOBS.get(ident,{}).copy()
    if not j:return page("Сессия истекла",[tile("Поиск","",search_action())])
    title=j["movie"].title
    key,s,e=j['key'],j['season'],j['episode']
    if s:title+=f" · Сезон {s}"
    if e:title+=f" · Серия {e}"
    if j["running"]:
        elapsed=int(time.monotonic()-j["started"])
        return page(title,[tile("Обновить",str(elapsed)+" сек. · "+j["stage"],"content:"+status_url(ident),layout="0,0,12,3")],j["stage"])
    retry=tile("Повторить","",link(key,s,e))
    if 'error' in j:
        return page(title,[retry],{"ambiguous":"Несколько потоков. Выбрать однозначно не удалось.","selection":"Плеер не показал список или HLS.","page":"Страница недоступна.","source_auth":"Ссылка найдена, но CDN отказал в доступе к HLS (401/403).","index_auth":"CDN отказал в доступе к вложенному HLS (401/403).","index_missing":"Мастер найден, но медиаплейлист не подтверждён."}.get(j['error'],"Ошибка плеера · "+j['error']))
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

def localize(playlist,job):
    aliases=job.get("aliases",{})
    def convert(uri):
        alias=aliases.get(uri)
        return protected_url(f"media-{job['id']}-{alias}.m3u8") if alias else uri
    return player.rewrite_uris(playlist,convert)

def media_output(ident,alias,head):
    with JOB_LOCK:
        job=JOBS.get(ident)
        if not job or not job.get("selected"):return None
        playlist=job.get("copies",{}).get(alias)
        if playlist and not head:print("MSX_MEDIA_PLAYLIST",flush=True)
        return playlist

def output(op,ident,index,head):
    with JOB_LOCK:
        j=JOBS.get(ident)
        if not j or j['running'] or j.get('data',(None,))[0]!='streams' or index>=len(j['data'][1]):return None
        label,url,playlist=j['data'][1][index]
        if op=='single':
            if index not in j.get('selected',set()) or not playlist:return None
            if not head:print("MSX_PLAYLIST_REQUEST",index,flush=True)
            return localize(playlist,j)
        if time.monotonic()-j['done']>100:
            return progress(ident) if op=='select' else {"error":"Обновите ссылку"}
        if op=='select':
            if not head:j.setdefault('selected',set()).add(index)
            target=protected_url(f"single-{ident}-{index}.m3u8")
            print("MSX_QUALITY",index,flush=True)
            return page(j['movie'].title+" · "+label,[
              tile("Воспроизвести",label,"video:"+target,layout="0,0,12,3"),
              tile("Сменить качество","","content:"+status_url(ident),layout="0,3,12,2")])
        if not head:j.setdefault('selected',set()).add(index)
        return {"url":protected_url(f"single-{ident}-{index}.m3u8")}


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
            return self.reply({"status":"ok", "mode":"catalog-hls", "version":VERSION,
                "active":True, "browser_key_configured":KEY_READY, "playwright_installed":CLIENT_READY,
                "github_bridge":False, "search":True}, head=head)
        if path in ("/", "/msx/start.json", "/msx/entry.json", "/msx/unlock"):
            if path in ("/", "/msx/start.json"):
                return self.reply({"name":"Dōruwa MSX • VPS NL", "version":VERSION,
                    "parameter":"content:" + protected_url("content.json")}, head=head)
            return self.reply(content(), head=head)
        parts = path.split("/")
        if len(parts) != 4 or parts[1] != "t" or not parts[2].isascii() or not hmac.compare_digest(parts[2], TOKEN):
            return self.reply({"error":"Not found"}, 404, head)
        action = parts[3]
        if action=="last.json" and self.headers.get("Host")=="127.0.0.1:18081" and self.headers.get("X-Local-View")=="1":
            with JOB_LOCK:
                j=next(reversed(JOBS.values()),None)
                if j and not j["running"] and j.get("data",(None,))[0]=="streams" and time.monotonic()-j["done"]<100:
                    if not head:j.setdefault("selected",set()).update(range(len(j["data"][1])))
                    return self.reply({"title":j["movie"].title,"season":j["season"],"episode":j["episode"],
                        "links":[{"quality":v[0],"url":protected_url(f"single-{j['id']}-{i}.m3u8")} for i,v in enumerate(j["data"][1])]},head=head)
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
        if match:return self.reply({} if head else wait_status(match[1]),head=head)
        match=re.fullmatch(r"media-([\w-]{22})-([a-f0-9]{24})\.m3u8",action)
        if match:
            value=media_output(match[1],match[2],head)
            if value is None:return self.reply({"error":"Index unavailable"},410,head)
            return self.reply(value,head=head,mime="application/vnd.apple.mpegurl")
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
    print("MSX catalog " + VERSION + " (quality selection, one-variant Master, no relay)", flush=True)
    print("RUNTIME Python=" + sys.version.split()[0] + " Playwright=" +
          (version("playwright") if CLIENT_READY else "missing"), flush=True)
    ThreadingHTTPServer(("127.0.0.1", int(os.environ.get("PORT", "18081"))), Handler).serve_forever()
END_FILE
cat > "$stage/player.py" <<'END_FILE'
"""One isolated player page per selection. Never persist signed media URLs."""
import re,time,ipaddress,socket
from urllib.request import Request,build_opener,HTTPRedirectHandler,ProxyHandler
from urllib.error import HTTPError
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

def rewrite_uris(text, convert):
    """Rewrite URI lines and quoted URI attributes without touching signed queries."""
    lines=[]
    for line in text.splitlines():
        line=line.strip()
        if not line:continue
        if not line.startswith('#'):
            line=convert(line)
        elif line.startswith('#EXT'):
            line=re.sub(r'([,:]URI=")([^"\r\n]+)(")',
                        lambda m:m[1]+convert(m[2])+m[3],line)
        lines.append(line)
    return "\n".join(lines)+"\n"

def normalize(url,text):
    def absolute(ref):
        u=urljoin(url,ref)
        if not catalog.https_url(u):raise ValueError("invalid HLS URI")
        return u
    return rewrite_uris(text,absolute)

def choices(url,raw):
    if len(raw)>1048576 or not catalog.https_url(url):return []
    data=raw.decode('utf-8-sig','strict').strip()
    if not data.startswith('#EXTM3U') or re.search(r'^#EXT-X-(?:SESSION-)?KEY:',data,re.M):return []
    manifest=parse_manifest(url,raw)
    if not manifest:return []
    try:
        playlist=normalize(url,data)
        if len(playlist.encode())>2*1048576:return []
        if manifest.kind=='master':
            result=[("Авто",url,playlist)]
            for uri,entry in manifest.entries:
                if not catalog.https_url(uri):continue
                q=quality_master(manifest,entry,SimpleNamespace(url=uri,seconds=0))
                if q:
                    label=(str(q['height'])+'p · ' if q['height'] else '')+f"{q['bandwidth']/1e6:.1f} Мбит/с"
                    result.append((label,uri,normalize(url,q['playlist'])))
            return result[:16]
        if manifest.kind=='film-length-vod':
            return [('Исходное качество',url,playlist)]
    except ValueError:return []
    return []


def index_refs(option):
    """Only variant and referenced rendition playlist URLs, never segment URLs."""
    label,url,body=option
    if not body or "#EXT-X-STREAM-INF:" not in body:return []
    refs=[url]
    for line in body.splitlines():
        if line.startswith("#EXT-X-MEDIA:"):
            m=re.search(r'(?:^|[:,])URI="([^"]+)"',line)
            if m and m[1] not in refs:refs.append(m[1])
    return refs

def ready_options(found,copies):
    masters=[opts for opts in found.values() if opts[0][0]=='Авто']
    if not masters:
        media=list(found.values())
        return media[0] if len(media)==1 else []
    candidates=[]
    for opts in masters:
        ready=[v for v in opts[1:] if all(u in copies for u in index_refs(v))]
        if ready:
            # Adaptive master may choose any child; expose it only when every advertised child is verified.
            auto_urls=set()
            for line in opts[0][2].splitlines():
                if line and not line.startswith('#'):auto_urls.add(line)
                elif line.startswith(('#EXT-X-MEDIA:', '#EXT-X-I-FRAME-STREAM-INF:')):
                    match=re.search(r'(?:^|[:,])URI="([^"]+)"',line)
                    if match:auto_urls.add(match[1])
            if len(ready)==len(opts)-1 and auto_urls and auto_urls.issubset(copies):
                ready=[opts[0]]+ready
            candidates.append(ready)
    return candidates[0] if len(candidates)==1 else []

class PublicRedirect(HTTPRedirectHandler):
    def redirect_request(self,req,fp,code,msg,headers,newurl):
        if not public(newurl):raise HTTPError(newurl,403,"Redirect not public",headers,fp)
        return super().redirect_request(req,fp,code,msg,headers,newurl)

def public_playlist(url):
    """Validate a playlist with ordinary HTTPS, without cookies, authorization or media bytes."""
    if not public(url):return None,"not_public"
    opener=build_opener(ProxyHandler({}),PublicRedirect())
    try:
        req=Request(url,headers={"Accept":"application/vnd.apple.mpegurl,application/x-mpegURL,text/plain,*/*;q=0.1",
                                 "User-Agent":"Mozilla/5.0"})
        with opener.open(req,timeout=4) as response:
            effective=response.geturl()
            if not public(effective):return None,"not_public"
            mime=response.headers.get_content_type().lower()
            if mime.startswith("video/") or (mime.startswith("audio/") and "mpegurl" not in mime):
                return None,"not_index"
            prefix=response.read(10)
            if not prefix.startswith((b"#EXTM3U",b"\xef\xbb\xbf#EXTM3U")):
                return None,"not_index"
            raw=prefix+response.read(1048577-len(prefix))
        opts=choices(effective,raw)
        if opts:return (effective,opts),"200"
        return None,"not_playlist"
    except HTTPError as exc:
        return None,str(exc.code)
    except Exception as exc:
        return None,type(exc).__name__

def public_media_index(url):
    """A variant or rendition must be a media playlist, not another master."""
    result,status=public_playlist(url)
    if not result:return None,status
    effective,options=result
    if options[0][0]=="Авто":return None,"not_media_index"
    return (effective,options[0][2]),status


def video_sources(frame):
    """Read declared video sources from this document without starting playback."""
    try:
        if frame.is_detached():return []
        values=frame.evaluate("""() => Array.from(document.querySelectorAll('video')).map(v => {
            const src = v.getAttribute('src') || v.currentSrc ||
                v.querySelector('source[src]')?.getAttribute('src');
            if (!src) return null;
            try { return new URL(src, document.baseURI).href; } catch (_) { return null; }
        })""")
    except Exception:return []
    if not isinstance(values,list):return []
    return list(dict.fromkeys(u for u in values if catalog.https_url(u)
                              and urlsplit(u).path.lower().endswith('.m3u8')))


def video_candidate(page,attempted):
    """Prefer one main-document HLS source, then one unambiguous iframe source."""
    main=video_sources(page.main_frame)
    if len(main)>1:return None
    if main and main[0] not in attempted:return main[0],"main"
    children=list(dict.fromkeys(u for f in page.frames if f!=page.main_frame
                                for u in video_sources(f)))
    if len(children)==1 and children[0] not in attempted:return children[0],"iframe"
    return None


def blocks(frame,kind):
    pattern=r'^(?:(\d+)\s*'+kind+'|'+kind+r'\s*(\d+))(?:$|\s*[-–—:.]\s*[^\n]*)$'
    loc=frame.locator('pjsdiv[fid]:visible')
    result={}
    for i,title in enumerate(loc.all_inner_texts()):
        m=re.fullmatch(pattern,title.strip(),re.I)
        if m:result[int(m[1] or m[2])]=loc.nth(i)
    return result

def scan(ctx,url,season=None,episode=None,timeout=75,stage=lambda s:None):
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
    pending=[]; accepted=set(); eligible=set(); found={}; copies={}; copied_bytes=0; tried=set(); denied=set(); armed=not serial
    def request(r):
        if armed:
            if len(eligible)<4096:eligible.add(r)
            if '.m3u8' in r.url.lower():
                if not accepted:stage("Обнаружен запрос HLS")
                accepted.add(r)
    def received(res):
        if res.request in eligible and 'mpegurl' in res.headers.get('content-type','').lower():
            accepted.add(res.request)
        if res.request in accepted and res.status>=400:
            stage("HLS · HTTP "+str(res.status))
    page.on("response",received)
    def finished(r):
        if r in accepted and len(pending)<32:pending.append(r)
    page.on('request',request)
    page.on('requestfinished',finished)
    stage("Загрузка страницы")
    resp=page.goto(url,wait_until='domcontentloaded',timeout=20000)
    if not resp or not resp.ok or catalog.film_url(page.url)!=url:raise RuntimeError('page')
    stage("Поиск плеера")
    selected=False;watch=False;last_play=0;play_attempts=0;first=None; fallback=False
    dom_tried=set();dom_denied=False;preferred=None
    while time.monotonic()-started<timeout:
        page.wait_for_timeout(250)
        # A movie can already expose its master in video[src] without a request event.
        # For serials keep the episode selection path unchanged, avoiding stale sources.
        if not serial and preferred is None and len(dom_tried)<3:
            candidate=video_candidate(page,dom_tried)
            if candidate:
                target,scope=candidate
                dom_tried.add(target)
                stage("HLS найден в video[src]" if scope=="main" else "HLS найден во фрейме")
                if target in found:
                    preferred=target
                else:
                    result,status=public_playlist(target)
                    print("HLS_DOM_CHECK",scope,status,flush=True)
                    if status in ("401","403"):dom_denied=True
                    if result:
                        effective,opts=result
                        preferred=effective
                        found[effective]=opts
                        if first is None:first=time.monotonic()
                        if opts[0][0]!="Авто":
                            body=opts[0][2]
                            if copied_bytes+len(body.encode())<=4*1048576:
                                copied_bytes+=len(body.encode())
                                copies[effective]=body
                                copies[target]=body
                        stage("Мастер получен. Ожидаем вложенный плейлист" if opts[0][0]=="Авто" else "Медиа-плейлист получен")
        if not watch and preferred is None:
            watch=click_exact(page.main_frame,('Смотреть','СМОТРЕТЬ','Смотреть онлайн','СМОТРЕТЬ ОНЛАЙН'))
            if watch:stage("Плеер открыт")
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
                    if not found:stage("Проверка плейлиста")
                    found[response.url]=opts
                    if opts[0][0]!="Авто" and copied_bytes+len(opts[0][2].encode())<=4*1048576:
                        body=opts[0][2]
                        copied_bytes+=len(body.encode())
                        copies[response.url]=body
                        original=r
                        for _ in range(12):
                            if original is None:break
                            if catalog.https_url(original.url):copies[original.url]=body
                            original=original.redirected_from
                    if first is None:
                        first=time.monotonic()
                        if opts[0][0]=="Авто":stage("Мастер получен. Ожидаем вложенный плейлист")
                    if opts[0][0]!="Авто":stage("Медиа-плейлист получен")
            except Exception as exc:
                print("MANIFEST_READ_ERROR="+type(exc).__name__,flush=True)
                continue
        if first is not None and (preferred is not None or time.monotonic()-first>=3.0):
            # A validated DOM source identifies the playing movie even if other
            # masters (such as trailers) also appeared among network requests.
            selected_indexes={preferred:found[preferred]} if preferred is not None else found
            masters=[opts for opts in selected_indexes.values() if opts[0][0]=='Авто']
            ready=ready_options(selected_indexes,copies)
            # Check only advertised indexes by ordinary unauthenticated requests. A denial is not bypassed.
            todo=list(dict.fromkeys(u for opts in masters for v in opts[1:] for u in index_refs(v)
                                    if u not in copies and u not in tried))
            if todo and len(tried)<8 and (preferred is not None or time.monotonic()-first>=5.0) and time.monotonic()-started<timeout-5:
                target=todo[0];tried.add(target)
                stage("Проверяем вложенный плейлист")
                index,status=public_media_index(target)
                print("HLS_INDEX_CHECK",status,flush=True)
                if status in ("401","403"):denied.add(target)
                if index:
                    effective,body=index
                    if copied_bytes+len(body.encode())<=4*1048576:
                        copied_bytes+=len(body.encode())
                        copies[target]=body
                        copies[effective]=body
                        stage("Медиа-плейлист подтверждён")
                ready=ready_options(selected_indexes,copies)
                todo=[u for u in todo if u not in copies and u not in tried]
            if ready and (not todo or len(tried)>=8 or time.monotonic()-first>=16.0):
                return ('streams',ready,copies)
        # With no usable DOM source, keep the ordinary network-capture path.
        if preferred is None and play_attempts<5 and time.monotonic()-last_play>5:
            last_play=time.monotonic()
            playing=False
            for f in page.frames:
                try:
                    if f.evaluate("() => Array.from(document.querySelectorAll('video')).some(v=>!v.paused&&!v.ended)"):
                        playing=True;break
                except Exception:pass
            if not playing:
                for f in page.frames:
                    if click_exact(f,('Play','Воспроизвести','Play video')):
                        play_attempts+=1
                        stage("Ожидание HLS")
                        break
                    btn=f.locator('.vjs-big-play-button:visible,.plyr__control--overlaid:visible,button[aria-label="Play"]:visible,.jw-icon-playback:visible,video[controls]:visible')
                    if btn.count()==1:
                        try:
                            btn.click(timeout=900)
                            play_attempts+=1
                            stage("Ожидание HLS")
                            break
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
    ready=ready_options({preferred:found[preferred]} if preferred is not None else found,copies)
    if ready:return ('streams',ready,copies)
    if denied:raise RuntimeError('index_auth')
    if any(opts[0][0]=='Авто' for opts in found.values()):raise RuntimeError('index_missing')
    if dom_denied:raise RuntimeError('source_auth')
    print("PLAYER_TIMEOUT", "armed="+str(armed), "season_selected="+str(selected), "requests="+str(len(accepted)), "found="+str(len(found)),flush=True)
    raise TimeoutError('selection')

def extract(*args,stage=lambda s:None):
    with local_chrome_context() as ctx:return scan(ctx,*args,stage=stage)
END_FILE
cat > "$stage/catalog.py" <<'END_FILE'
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


END_FILE
cat > "$stage/vps_probe.py" <<'END_FILE'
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
            browser.close()


END_FILE
cat > "$stage/check.py" <<'END_FILE'
import os,json,time,sys,urllib.request,urllib.parse
from pathlib import Path
conf=dict(x.split('=',1) for x in Path('/etc/doruwa-msx/access.env').read_text().splitlines())
base=conf["MSX_BASE"]
def get(u):
    if not u.startswith(base+'/'):raise ValueError('unexpected address')
    with urllib.request.urlopen('http://127.0.0.1:18081'+u[len(base):],timeout=18) as res:return json.load(res)
def follow(item):
    action=item['action']
    if not action.startswith('content:'):raise ValueError('no content action')
    return get(action[8:])
def check():
    start=get(base+'/msx/start.json')
    assert start['version']=='2.0.5'
    menu=follow({'action':start['parameter']})
    assert 'search.json?' in menu['items'][0]['action']
    print('MSX_MENU=OK',flush=True)
    if 'live' not in sys.argv:return
    q=menu['items'][0]['action'].split('interaction:',1)[1].split('|')[0].replace('{INPUT}',urllib.parse.quote('Синтел'))
    results=get(q)
    print("SEARCH_CARDS="+str(len(results['items'])),flush=True)
    card=next(x for x in results['items'] if x['title']=='Синтел')
    page=follow(follow(card)['items'][0])
    for _ in range(14):
        first=page['items'][0]
        if first['title']!='Обновить':break
        print("MSX_WAIT="+first['titleFooter'],flush=True)
        page=follow(first)
    if page['hint']!='Выберите качество':
        print('HLS_FAIL='+page.get('hint','unknown'))
        return
    selected=follow(page['items'][min(len(page['items'])-1,1)])
    assert selected['items'][0]['action'].startswith('video:https://')
    target=selected['items'][0]['action'][6:]
    if target.startswith(base+'/') and target.endswith('.m3u8'):
        with urllib.request.urlopen('http://127.0.0.1:18081'+target[len(base):],timeout=5) as r:
            assert r.read(7)==b'#EXTM3U'
        print('MASTER_HTTP_OK',flush=True)
    print("HLS_MENU_OK="+str(len(page['items'])),flush=True)
try:check()
except Exception as exc:
    print('CHECK_ERROR='+type(exc).__name__,flush=True)
    sys.exit(1)
END_FILE
cat > "$stage/unit" <<'END_FILE'
[Unit]
Description=Doruwa MSX
After=network-online.target nftables.service nginx.service
Wants=network-online.target
[Service]
User=doruwa-sintel-test
Group=doruwa-sintel-test
WorkingDirectory=/opt/doruwa-msx/current
EnvironmentFile=/etc/doruwa-msx/access.env
Environment=HOME=/var/lib/doruwa-sintel-test
Environment=PYTHONDONTWRITEBYTECODE=1
ExecStart=/opt/doruwa-sintel-vps-test/venv/bin/python -u /opt/doruwa-msx/current/msx_app.py
ExecStartPost=+/opt/doruwa-msx/firewall open
ExecStopPost=+/opt/doruwa-msx/firewall close
Restart=always
RestartSec=4
TimeoutStopSec=15
MemoryHigh=850M
MemoryMax=1100M
TasksMax=256
UMask=0077
[Install]
WantedBy=multi-user.target

END_FILE
cat > "$stage/firewall" <<'END_FILE'
#!/bin/bash
set -eu
rule=$(nft -a list chain inet vps_filter input | awk '/comment "doruwa-msx-9444"/ {print $NF;exit}')
if [ "$1" = open ]; then
    if [ -z "$rule" ]; then
        nft 'insert rule inet vps_filter input meta nfproto ipv4 tcp dport 9444 accept comment "doruwa-msx-9444"'
    fi
elif [[ "$rule" =~ ^[0-9]+$ ]]; then
    nft delete rule inet vps_filter input handle "$rule"
fi

END_FILE
chmod 644 "$stage"/*.py
chmod 755 "$stage/firewall"
"$py" -m py_compile "$stage"/*.py
if [ ! -e "$conf" ]; then
    python3 - "$host" <<'PY' > "$conf"
import secrets,sys
print("MSX_TOKEN="+secrets.token_urlsafe(32))
print("MSX_BASE=https://"+sys.argv[1]+":9444")
print("PORT=18081")
PY
fi
chmod 600 "$conf"
if [ ! -e "$root/catalog.json" ];then
    if [ -f "$old/catalog.json" ]; then cp "$old/catalog.json" "$root/catalog.json";else echo '[]' > "$root/catalog.json";fi
fi
chown root:"$account" "$root/catalog.json"
chmod 640 "$root/catalog.json"
ln -s "$root/catalog.json" "$stage/catalog.json"
backup=$(mktemp -d "$root/backup.XXXXXXXX")
for f in "$ng" "$unit" "$root/firewall";do if [ -f "$f" ];then cp -a "$f" "$backup/";fi;done
prev=$(readlink "$root/current" || true)
enabled=0; active=0
systemctl is-enabled --quiet doruwa-msx 2>/dev/null && enabled=1
systemctl is-active --quiet doruwa-msx && active=1
rollback(){
    trap - ERR
    set +e
    echo "INSTALL_FAILED line=$1 restoring previous configuration"
    systemctl stop doruwa-msx
    if [ "$enabled" = 0 ];then systemctl disable doruwa-msx;fi
    for f in "$ng" "$unit" "$root/firewall";do
        if [ -e "$backup/${f##*/}" ];then cp -a "$backup/${f##*/}" "$f";else rm -f "$f";fi
    done
    if [ -n "$prev" ];then ln -sfnT "$prev" "$root/current";else rm -f "$root/current";fi
    systemctl daemon-reload
    if [ "$active" = 1 ];then systemctl start doruwa-msx;fi
    nginx -t && systemctl reload nginx
    exit 1
}
trap 'rollback "$LINENO"' ERR
install -m 755 "$stage/firewall" "$root/firewall"
install -m 644 "$stage/unit" "$unit"
ln -sfnT "$stage" "$root/current"
systemctl daemon-reload
systemctl enable doruwa-msx
systemctl restart doruwa-msx
curl -fs --retry 6 --retry-connrefused --retry-delay 1 --max-time 3 http://127.0.0.1:18081/healthz >/dev/null
python3 "$stage/check.py"
cat > "$ng" <<NG
server {
    listen 9444 ssl;
    server_name $host;
    ssl_certificate /etc/letsencrypt/live/$host/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$host/privkey.pem;
    access_log off;
    error_log /dev/null crit;
    location / {
        proxy_set_header X-Local-View "";
        proxy_read_timeout 30s;
        proxy_pass http://127.0.0.1:18081;
    }
    location /sintel-test/ {
        proxy_set_header X-Local-View "";
        proxy_pass http://127.0.0.1:18081/;
    }
}
NG
nginx -t
systemctl reload nginx
sleep 1
curl -fsS --max-time 6 --connect-to "$host:9444:127.0.0.1:9444" "https://$host:9444/msx/start.json" | python3 -c 'import json,sys;assert json.load(sys.stdin)["version"]=="2.0.5"'
systemctl is-active --quiet doruwa-msx
trap - ERR
systemctl stop doruwa-sintel-msx-test 2>/dev/null || true
cat > /root/doruwa-msx-links.py <<'LINKS'
import json,urllib.request
from pathlib import Path
conf=dict(x.split('=',1) for x in Path('/etc/doruwa-msx/access.env').read_text().splitlines())
req=urllib.request.Request('http://127.0.0.1:18081/t/'+conf['MSX_TOKEN']+'/last.json',headers={'X-Local-View':'1'})
with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req,timeout=3) as r:
    print(json.dumps(json.load(r),ensure_ascii=False,indent=2))
LINKS
chmod 600 /root/doruwa-msx-links.py
echo "SERVICE=active HTTPS=OK MSX=$host:9444"
echo "MSX opens without PIN"
echo "Checking Sintel through the MSX interface"
python3 "$stage/check.py" live || echo LIVE_CHECK_FAILED
journalctl -u doruwa-msx.service -n 25 -o cat --no-pager | grep -E '^(MSX_|PLAYER_TIMEOUT|MANIFEST_READ_ERROR)' || true

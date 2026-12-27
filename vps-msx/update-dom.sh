#!/bin/bash
set -Eeuo pipefail
umask 077
[ "$(id -u)" -eq 0 ] || { echo "Run as root";exit 1; }
d=/opt/doruwa-msx/current
s=doruwa-msx.service
py=/opt/doruwa-sintel-vps-test/venv/bin/python
[ -x "$py" ] && [ -f "$d/msx_app.py" ] && [ -f "$d/player.py" ] && [ -f "$d/check.py" ] || { echo "Existing Doruwa MSX service or runtime not found";exit 1; }
grep -Eq '^VERSION = "2\.0\.[245]"$' "$d/msx_app.py" || { echo "Expected MSX 2.0.2 or 2.0.4/2.0.5; no files changed";exit 1; }
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cat > "$stage/msx_app.py" <<'END_msx_app_py'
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
END_msx_app_py
cat > "$stage/player.py" <<'END_player_py'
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
END_player_py
cat > "$stage/check.py" <<'END_check_py'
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
END_check_py
cat > "$stage/test_hls.py" <<'END_test_hls_py'
import os,json,unittest,threading,urllib.request,urllib.parse,time
from unittest.mock import patch
os.environ.update(MSX_TOKEN="localxxxxxxxxxxxxxxxxxxxxx",MSX_BASE="https://example.test:9444")
os.environ.pop("MSX_PIN",None)
import msx_app as app,player,catalog
ROOT='https://cdn.example.test/content-router/r/token/anon/episode/'
MEDIA=b'''#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:30
#EXT-X-MAP:URI="init.mp4?token=abc%2Bdef"
#EXTINF:30,
/movies/files/seg-1-v1.ts?token=abc%2Bdef
#EXTINF:30,
seg-2-v1.ts
#EXTINF:30,
seg-3-v1.ts
#EXT-X-ENDLIST
'''
MASTER=b'''#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="sound",NAME="Original",DEFAULT=YES,URI="/audio/index"
#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720,AUDIO="sound"
/video/index?token=abc%2Bdef
'''
class Tests(unittest.TestCase):
    def setUp(self):
        app.JOBS.clear()
        self.s=app.ThreadingHTTPServer(('127.0.0.1',0),app.Handler)
        threading.Thread(target=self.s.serve_forever,daemon=True).start()
    def tearDown(self):
        self.s.shutdown()
        self.s.server_close()
    def get(self,url):
        url=url.replace(app.BASE,f'http://127.0.0.1:{self.s.server_port}',1)
        with urllib.request.urlopen(url,timeout=3) as r:return r.headers,r.read()
    def data(self,url):return json.loads(self.get(url)[1])
    def choose(self,data,index):
        m=catalog.Movie('Слёзы стали',page='https://kinovod.xyz/film/327640-slezy-stali')
        key=catalog.register(m)
        with patch.object(player,'extract',return_value=data):
            app.pick(key,0,0)
        id=next(iter(app.JOBS))
        response=self.data(app.protected_url(f'select-{id}-{index}.json'))
        action=response['items'][0]['action']
        self.assertTrue(action.startswith('video:'+app.BASE))
        url=action[6:]
        self.assertTrue(url.endswith('.m3u8'))
        return self.get(url)
    def test_normalize_direct_media(self):
        choices=player.choices(ROOT,MEDIA)
        self.assertEqual(len(choices),1)
        h,body=self.choose(('streams',choices,{}),0)
        self.assertEqual(h.get_content_type(),'application/vnd.apple.mpegurl')
        self.assertIn(b'https://cdn.example.test/movies/files/seg-1-v1.ts?token=abc%2Bdef',body)
        self.assertIn((ROOT+'seg-3-v1.ts').encode(),body)
        self.assertIn((ROOT+'init.mp4?token=abc%2Bdef').encode(),body)
    def test_auto_and_fixed_master(self):
        video='https://cdn.example.test/video/index?token=abc%2Bdef'
        audio='https://cdn.example.test/audio/index'
        copies={video:player.normalize(ROOT,MEDIA.decode()),audio:player.normalize(ROOT,MEDIA.decode())}
        options=player.choices(ROOT,MASTER)
        self.assertEqual(len(options),2)
        for i in [0,1]:
            app.JOBS.clear()
            h,body=self.choose(('streams',options,copies),i)
            lines=body.decode().splitlines()
            self.assertTrue(lines[-1].startswith(app.BASE))
            self.assertTrue(lines[-1].endswith('.m3u8'))
            self.assertIn('URI="'+app.BASE,body.decode())
            h,child=self.get(lines[-1])
            self.assertEqual(h.get_content_type(),'application/vnd.apple.mpegurl')
            self.assertIn((ROOT+'seg-3-v1.ts').encode(),child)
    def test_key_rejected(self):
        self.assertEqual(player.choices(ROOT,MEDIA.replace(b'#EXTINF:30,',b'#EXT-X-KEY:METHOD=AES-128,URI="key"\n#EXTINF:30,',1)),[])
    def test_bad_uri(self):
        self.assertEqual(player.choices(ROOT,MEDIA.replace(b'seg-3-v1.ts',b'file:///tmp/secret')),[])
    def test_start_no_pin(self):
        start=self.data(app.BASE+'/msx/start.json')
        self.assertEqual(start['version'],'2.0.5')
        self.assertIn('Фильмы и сериалы',self.data(start['parameter'][8:])['items'][0]['title'])
if __name__=='__main__':unittest.main()
END_test_hls_py
cat > "$stage/test_ready.py" <<'END_test_ready_py'
import os,unittest
from unittest.mock import patch,MagicMock
from types import SimpleNamespace
import player
from test_hls import ROOT,MEDIA
MOVIE='https://kinovod.xyz/film/327640-slezy-stali'
CHILD='https://cdn.example.test/video/720?token=abc%2Bdef'
CHILD2='https://cdn.example.test/video/1080'
MASTER=('#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720\n'+CHILD+
        '\n#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080\n'+CHILD2+'\n').encode()
class EventPage:
 def __init__(self,media_at=None,direct=False):
    self.main_frame=self;self.frames=[self];self.events={};self.now=0
    self.media_at=media_at;self.sent=False;self.direct=direct
 def on(self,name,fn):self.events[name]=fn
 def set_default_timeout(self,*a):pass
 def is_detached(self):return False
 def evaluate(self,*a):return False
 def send(self,url,body,alias=None):
    r=MagicMock()
    r.url=url
    r.redirected_from=SimpleNamespace(url=alias,redirected_from=None) if alias else None
    response=r.response.return_value
    response.ok=True;response.status=200;response.request=r
    response.url=url;response.body.return_value=body
    response.headers={'content-type':'application/vnd.apple.mpegurl','content-length':str(len(body))}
    self.events['request'](r)
    self.events['response'](response)
    self.events['requestfinished'](r)
 def goto(self,url,**kw):
    self.url=url
    self.send(ROOT,MEDIA if self.direct else MASTER)
    return MagicMock()
 def wait_for_timeout(self,t):
    self.now+=t/1000
    if self.media_at is not None and not self.sent and self.now>=self.media_at:
        self.sent=True
        self.send(ROOT+'child',MEDIA,CHILD)
 def locator(self,sel):return MagicMock()

class Readiness(unittest.TestCase):
 def run_scan(self,pg,result,timeout=24):
    ctx=MagicMock();ctx.new_page.return_value=pg
    with patch.object(player,'click_exact',return_value=True),patch.object(player.time,'monotonic',side_effect=lambda:pg.now),patch.object(player,'public_media_index',side_effect=result if callable(result) else None,return_value=None if callable(result) else result):
        return player.scan(ctx,MOVIE,timeout=timeout)
 def test_401_without_child_fails_closed(self):
    pg=EventPage()
    with self.assertRaisesRegex(RuntimeError,'index_auth'):
        self.run_scan(pg,(None,'401'))
    self.assertGreater(pg.now,15)
 def test_late_browser_media_is_not_lost(self):
    pg=EventPage(media_at=12)
    kind,options,copies=self.run_scan(pg,(None,'401'))
    self.assertGreaterEqual(pg.now,12)
    self.assertEqual(len(options),1)
    self.assertEqual(options[0][1],CHILD)
    self.assertNotEqual(options[0][0],'Авто')
    self.assertIn(CHILD,copies)
 def test_public_indexes_keep_working_master(self):
    pg=EventPage()
    def direct(url):
        return ((url,player.normalize(ROOT,MEDIA.decode())),'200')
    kind,options,copies=self.run_scan(pg,direct)
    self.assertEqual(len(options),3)
    self.assertEqual(options[0][0],'Авто')
    self.assertIn(CHILD2,copies)
 def test_direct_media_unchanged(self):
    pg=EventPage(direct=True)
    kind,options,copies=self.run_scan(pg,(None,'401'))
    self.assertEqual(len(options),1)
    self.assertEqual(options[0][0],'Исходное качество')
 def test_rendition_must_be_verified(self):
    body=b'#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="sound",NAME="Original",URI="/audio/index"\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720,AUDIO="sound"\n'+CHILD.encode()+b'\n'
    choices=player.choices(ROOT,body)
    self.assertFalse(player.ready_options({ROOT:choices},{CHILD:'index'}))
    ready=player.ready_options({ROOT:choices},{CHILD:'index','https://cdn.example.test/audio/index':'index'})
    self.assertTrue(ready)
class DirectIndex(unittest.TestCase):
 def test_401_is_not_retried_or_rewritten(self):
    from urllib.error import HTTPError
    with patch.object(player,'public',return_value=True),patch.object(player,'build_opener') as opener:
        opener.return_value.open.side_effect=HTTPError(CHILD,401,"Unauthorized",{},None)
        self.assertEqual(player.public_media_index(CHILD),(None,"401"))
        self.assertEqual(opener.return_value.open.call_count,1)
        request=opener.return_value.open.call_args.args[0]
        self.assertIsNone(request.get_header('Cookie'))
        self.assertIsNone(request.get_header('Authorization'))
 def test_public_media_index_preserved(self):
    import io
    class R(io.BytesIO):
        def geturl(self):return CHILD
    r=R(MEDIA);r.headers=MagicMock()
    r.headers.get_content_type.return_value='application/vnd.apple.mpegurl'
    with patch.object(player,'public',return_value=True),patch.object(player,'build_opener') as opener:
        opener.return_value.open.return_value=r
        value,status=player.public_media_index(CHILD)
        self.assertEqual(status,"200")
        self.assertIn('https://cdn.example.test/movies/files/seg-1-v1.ts?token=abc%2Bdef',value[1])
if __name__=='__main__':unittest.main()
END_test_ready_py
cat > "$stage/test_dom.py" <<'END_test_dom_py'
"""Synthetic DOM-source and network-fallback tests; no external media requests."""
import unittest
from unittest.mock import patch,MagicMock
import player
from test_hls import MEDIA,ROOT
from test_ready import EventPage,MASTER,CHILD,CHILD2,MOVIE

DIRECT='https://cdn.example.test/film/master-v1-a1.m3u8?token=x%2By'
OTHER='https://cdn2.example.test/film/master.m3u8'

class Frame:
    def __init__(self,srcs):self.srcs=srcs
    def is_detached(self):return False
    def evaluate(self,script,*args):return self.srcs

class DomPage(EventPage):
    def __init__(self,main=None,children=(),network=False,**kw):
        super().__init__(**kw)
        self.srcs=main or []
        self.frames=[self]+[Frame(srcs) for srcs in children]
        self.network=network
    def evaluate(self,script,*args):
        return self.srcs if "v.getAttribute('src')" in script else False
    def goto(self,url,**kw):
        self.url=url
        if self.network:return super().goto(url,**kw)
        return MagicMock()


def loaded(url,body=MASTER):
    return ((url,player.choices(url,body)),"200")

def valid_index(url):
    return ((url,player.normalize(ROOT,MEDIA.decode())),"200")

class Candidates(unittest.TestCase):
    def test_https_hls_only_and_deduplicated(self):
        frame=Frame([None,DIRECT,DIRECT,'blob:https://example.test/x',
                     'http://example.test/index.m3u8','https://example.test/movie.mp4'])
        self.assertEqual(player.video_sources(frame),[DIRECT])
    def test_main_before_iframe(self):
        page=DomPage([DIRECT],[[OTHER]])
        self.assertEqual(player.video_candidate(page,set()),(DIRECT,'main'))
        self.assertEqual(player.video_candidate(page,{DIRECT}),(OTHER,'iframe'))
    def test_iframe(self):
        page=DomPage([],[[DIRECT],[DIRECT]])
        self.assertEqual(player.video_candidate(page,set()),(DIRECT,'iframe'))
    def test_multiple_candidates_not_guessed(self):
        self.assertIsNone(player.video_candidate(DomPage([DIRECT,OTHER]),set()))
        self.assertIsNone(player.video_candidate(DomPage([],[[DIRECT],[OTHER]]),set()))

class DomScan(unittest.TestCase):
    def run_scan(self,pg,playlist=loaded,index=valid_index,**kwargs):
        ctx=MagicMock();ctx.new_page.return_value=pg
        stages=[]
        def effect(value):return value if callable(value) else lambda _:value
        with patch.object(player,'click_exact',return_value=True) as click, \
             patch.object(player.time,'monotonic',side_effect=lambda:pg.now), \
             patch.object(player,'public_playlist',side_effect=effect(playlist)) as fetch, \
             patch.object(player,'public_media_index',side_effect=effect(index)) as check:
            result=player.scan(ctx,kwargs.pop('url',MOVIE),timeout=24,stage=stages.append,**kwargs)
            self.fetch=fetch;self.check=check;self.click=click;self.stages=stages
            return result
    def test_dom_master_no_network_events(self):
        pg=DomPage([DIRECT],[[OTHER]])
        kind,options,copies=self.run_scan(pg)
        self.assertEqual(kind,'streams')
        self.assertEqual(len(options),3)
        self.assertEqual(options[0][1],DIRECT)
        self.assertIn(CHILD,copies)
        self.assertIn(CHILD2,copies)
        self.fetch.assert_called_once_with(DIRECT)
        self.click.assert_not_called()
        self.assertLess(pg.now,3)
        self.assertIn('HLS найден в video[src]',self.stages)
    def test_iframe_media(self):
        kind,options,copies=self.run_scan(DomPage([],[[DIRECT]]),playlist=lambda u:loaded(u,MEDIA))
        self.assertEqual(len(options),1)
        self.assertEqual(options[0][1],DIRECT)
        self.assertIn(DIRECT,copies)
        self.fetch.assert_called_once_with(DIRECT)
        self.check.assert_not_called()
        self.assertIn('HLS найден во фрейме',self.stages)
    def test_iframe_after_main_rejected(self):
        def playlists(url):return (None,'401') if url==DIRECT else loaded(url,MEDIA)
        _,options,_=self.run_scan(DomPage([DIRECT],[[OTHER]]),playlist=playlists)
        self.assertEqual(options[0][1],OTHER)
        self.assertEqual([x.args[0] for x in self.fetch.call_args_list],[DIRECT,OTHER])
    def test_failed_dom_uses_network(self):
        _,options,_=self.run_scan(DomPage([DIRECT],network=True,direct=True),playlist=(None,'403'))
        self.assertEqual(options[0][1],ROOT)
        self.fetch.assert_called_once_with(DIRECT)
    def test_missing_dom_uses_existing_network(self):
        _,options,_=self.run_scan(DomPage([],network=True,direct=True))
        self.assertEqual(options[0][1],ROOT)
        self.fetch.assert_not_called()
    def test_prefer_dom_over_unrelated_master_event(self):
        _,options,_=self.run_scan(DomPage([DIRECT],network=True))
        self.assertEqual(options[0][1],DIRECT)
        self.assertEqual(len(options),3)
    def test_dom_master_denied_children_does_not_publish(self):
        with self.assertRaisesRegex(RuntimeError,'index_auth'):
            self.run_scan(DomPage([DIRECT]),index=(None,'401'))
    def test_denied_master_without_network_reports_source_auth(self):
        with self.assertRaisesRegex(RuntimeError,'source_auth'):
            self.run_scan(DomPage([DIRECT]),playlist=(None,'401'))
    def test_serial_season_selection_unchanged(self):
        with patch.object(player,'blocks',return_value={1:MagicMock(),2:MagicMock()}), \
             patch.object(player,'video_candidate') as candidate:
            result=self.run_scan(DomPage([DIRECT]),url='https://kinovod.xyz/serial/123-test')
        self.assertEqual(result,('seasons',[1,2]))
        candidate.assert_not_called()
        self.fetch.assert_not_called()

class ManifestOnly(unittest.TestCase):
    def test_playlist_fetch_accepts_master(self):
        import io
        class Response(io.BytesIO):
            def geturl(self):return DIRECT
        response=Response(MASTER)
        response.headers=MagicMock()
        response.headers.get_content_type.return_value='application/vnd.apple.mpegurl'
        with patch.object(player,'public',return_value=True),patch.object(player,'build_opener') as opener:
            opener.return_value.open.return_value=response
            result,status=player.public_playlist(DIRECT)
        self.assertEqual(status,'200')
        self.assertEqual(result[1][0][0],'Авто')
        self.assertEqual(result[1][0][1],DIRECT)
    def test_media_body_not_read(self):
        response=MagicMock()
        response.__enter__.return_value=response
        response.geturl.return_value=DIRECT
        response.headers.get_content_type.return_value='video/mp4'
        with patch.object(player,'public',return_value=True),patch.object(player,'build_opener') as opener:
            opener.return_value.open.return_value=response
            self.assertEqual(player.public_playlist(DIRECT),(None,'not_index'))
        response.read.assert_not_called()

if __name__=='__main__':unittest.main()
END_test_dom_py
cp "$d/catalog.py" "$d/vps_probe.py" "$stage/"
echo "=== DOM + HLS LOCAL TESTS ==="
(cd "$stage" && "$py" -m unittest -q test_hls test_ready test_dom)
backup=$(mktemp -d /opt/doruwa-msx/dom-backup.XXXXXXXX)
cp -a "$d/msx_app.py" "$d/player.py" "$d/check.py" "$backup/"
rollback() {
    trap - ERR
    set +e
    cp -a "$backup/msx_app.py" "$backup/player.py" "$backup/check.py" "$d/"
    if systemctl restart "$s" && curl -fs --retry 5 --retry-connrefused --retry-delay 1 --max-time 3 http://127.0.0.1:18081/healthz >/dev/null; then
        echo "UPDATE_FAILED: restored original files and service"
    else
        echo "UPDATE_FAILED: restore attempted, check service; backup=$backup"
    fi
    exit 1
}
trap rollback ERR
install -m 0644 "$stage/msx_app.py" "$stage/player.py" "$stage/check.py" "$d/"
systemctl restart "$s"
curl -fs --retry 5 --retry-connrefused --retry-delay 1 --max-time 3 http://127.0.0.1:18081/healthz >/dev/null
"$py" "$d/check.py"
trap - ERR
echo "MSX_2.0.5=OK"

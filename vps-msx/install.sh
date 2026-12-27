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
from urllib.parse import parse_qs, urlsplit, urljoin, urlencode

import catalog
import player
import cinema
TOKEN = os.environ.get("MSX_TOKEN", "")
BASE = os.environ.get("MSX_BASE", "http://127.0.0.1:10000").rstrip("/")
if len(TOKEN) < 20:
    raise SystemExit("Missing access configuration")
KEY_READY = True
CLIENT_READY = importlib.util.find_spec("playwright") is not None
VERSION = "2.0.9"
CONTROL_HLS = "https://demo-public.gvideo.io/videos/2675_w6nGXEimHz4Z6t1j/master.m3u8"
CONTROL_BUNNY = "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8"
JOB_LOCK = threading.RLock()
JOBS = {}
STREAM_TTL = 100
def valid_hls(raw):
    p = urlsplit(raw)
    if p.scheme != "https" or not p.hostname or p.username or p.password or ".m3u8" not in p.path.lower() or any(ord(c) < 32 for c in raw):
        raise ValueError("Invalid HLS URL")
    return raw

def tile(title, footer, action, layout="0,0,6,3", **kwargs):
    return {"layout": layout, "title": title, "titleFooter": footer, "action": action, "color": cinema.CARD, "round": True, **kwargs}

def page(headline, items, hint=""):
    return cinema.decorate({"type": "pages", "headline": headline, "hint": hint, "flag": "doruwa",
            "template": {"type": "default", "layout": "0,0,6,3"}, "items": items}, BASE)

def protected_url(endpoint):
    return BASE + "/t/" + TOKEN + "/" + endpoint

def status_url(job_id):
    return protected_url("job-" + job_id + ".json") + "?r=" + secrets.token_hex(4)

def search_action(language="ru"):
    language="en" if language=="en" else "ru"
    return ("content:request:interaction:"+protected_url("search.json")+
            "?input={INPUT}|default|"+language+"|Фильмы и сериалы@https://msx.benzac.de/interaction/input.html")


def screen(endpoint,**params):
    return "content:"+protected_url(endpoint)+(('?' + urlencode(params)) if params else '')


def card_action(movie):
    return screen("movie-"+catalog.register(movie)+".json")


def content(head=False):
    # The original Cinema navigation and focus effects; actual Kinovod metadata.
    movies,note=(catalog.local_library()[:10],"") if head else cinema.home_movies()
    with JOB_LOCK:job=next(reversed(JOBS.values()),None)
    pages=[]
    for offset in range(0,max(1,len(movies)),5):
        items=[cinema.control(BASE,"0,0,2,1","RU","search",search_action()),
               cinema.control(BASE,"2,0,2,1","ENG","language",search_action("en")),
               cinema.control(BASE,"4,0,4,1","Новинки","new-releases",screen("new.json",view="results")),
               cinema.control(BASE,"8,0,4,1","Каталог","catalog",screen("catalog.json"))]
        items.extend(cinema.poster_card(BASE,m,card_action(m),f"{1+2*i},1,2,4") for i,m in enumerate(movies[offset:offset+5]))
        nav=[("Фильмы","catalog",screen("catalog.json",kind="movie",view="results")),
             ("Сериалы","tv",screen("catalog.json",kind="tv",view="results")),
             ("Доступные HLS","bookmark",screen("library.json"))]
        if job:nav.append(("Текущая сессия","history","content:"+status_url(job["id"])))
        width=12//len(nav)
        items.extend(cinema.control(BASE,f"{i*width},5,{width},1",title,icon,dest) for i,(title,icon,dest) in enumerate(nav))
        pages.append({"items":cinema.focus_style(items,BASE)})
    return cinema.decorate({"type":"pages","headline":"Кинотеатр","hint":note,"pages":pages},BASE)


def result_page(headline,movies,note="",options=None):
    movies=list(movies)[:100]
    pages=cinema.poster_pages(BASE,movies,card_action)
    if not pages:
        data=page(headline,[tile("Новый поиск","",search_action(),icon="search",layout="0,0,6,2")],note or "Ничего не найдено.")
    else:
        data=cinema.decorate({"type":"pages","headline":headline,"hint":note,"pages":pages},BASE)
    if options:data["options"]={"type":"list","caption":"Фильтры / Menu","template":{"type":"button","layout":"0,0,6,1"},"items":options}
    return data


def search_results(headline,movies,note="",options=None):
    items=[]
    for movie in list(movies)[:10]:
        item=cinema.poster_card(BASE,movie,card_action(movie),"0,0,3,4")
        # A templated item must inherit its position from the root template.
        for field in ("layout","type","selection","id"):
            item.pop(field,None)
        items.append(item)
    if not items:items=[{"title":"Ничего не найдено","icon":"search","action":search_action()}]
    data=cinema.decorate({"type":"pages","headline":headline,"hint":note,
        "template":{"type":"separate","layout":"0,0,3,4","imageFiller":"fit","imageOverlay":0,"enumerate":False},"items":items},BASE)
    if options:data['options']={"type":"list","caption":"Сортировка / Menu","template":{"type":"button","layout":"0,0,6,1"},"items":options}
    return data


def search_page(query,sort="relevance"):
    query=catalog.clean(query,80)
    movies,note=catalog.search(query)
    print("MSX_UI_SEARCH results="+str(len(movies)),flush=True)
    if sort=="year":movies=sorted(movies,key=lambda m:(cinema.year_of(m),cinema.rating_of(m)),reverse=True)
    elif sort=="rating":movies=sorted(movies,key=lambda m:cinema.rating_of(m),reverse=True)
    else:sort="relevance"
    options=[{"title":label,"action":screen("search.json",input=query,sort=value)}
             for value,label in (("relevance","По релевантности"),("year","По году"),("rating","По рейтингу")) if value!=sort]
    options.append({"title":"Новый поиск","action":search_action()})
    return search_results(query or "Поиск",movies,note or ("" if movies else "Ничего не найдено."),options)


def explicit_page(headline,items,hint=""):
    # Non-templated items with manual layouts belong in pages, never root items.
    return cinema.decorate({"type":"pages","headline":headline,"hint":hint,
        "pages":[{"items":cinema.focus_style(items,BASE)}]},BASE)


def catalog_view(params,new=False,head=False):
    state=cinema.parse_state(params)
    if new and 'view' not in params:state['view']='results'
    def dest(**updates):return screen("catalog.json",**dict(state,**updates))
    def option(title,**updates):return {"title":title,"action":dest(**dict({'page':1},**updates))}
    view=state['view']
    kind=state['kind'];year=state['year'];country=state['country'];rating=state['rating'];sort=state['sort']
    if view=='filters':
        entries=[("Фильмы"+(" ✓" if kind=="movie" else ""),"catalog",dest(kind="movie",page=1)),
                 ("Сериалы"+(" ✓" if kind=="tv" else ""),"tv",dest(kind="tv",page=1)),
                 ("Год: "+(year or "любой"),"catalog",dest(view="year")),
                 ("Страна: "+cinema.COUNTRIES[country],"language",dest(view="country")),
                 ("Рейтинг: "+(rating+"+" if rating else "любой"),"star",dest(view="rating")),
                 ("Сортировка: "+cinema.SORTS[sort],"new-releases",dest(view="sort")),
                 ("Сбросить фильтры","settings",screen("catalog.json",kind=kind)),
                 ("Показать","play-circle",dest(view="results",page=1))]
        items=[cinema.control(BASE,f"{6*(i%2)},{i//2},6,1",title,icon,action,cinema.PRIMARY if i==7 else cinema.PANEL) for i,(title,icon,action) in enumerate(entries)]
        return explicit_page("Каталог • фильтры",items)
    if view!='results':
        if view=='year': choices=[("","Любой")]+[(str(y),str(y)) for y in range(time.gmtime().tm_year+1,1899,-1)]
        elif view=='country':choices=list(cinema.COUNTRIES.items())
        elif view=='rating':choices=[("","Любой")]+[(v,v+"+") for v in ("6","7","8","9")]
        else:choices=list(cinema.SORTS.items())
        items=[option(label+(" ✓" if state[view]==value else ""),view="filters",**{view:value}) for value,label in choices]
        headline={"year":"Год","country":"Страна","rating":"Рейтинг","sort":"Сортировка"}[view]
        return cinema.decorate({"type":"pages","headline":headline,"template":{"type":"button","layout":"0,0,3,1"},"items":items},BASE)
    try:movies,total,local_filter=([],1,False) if head else cinema.browse(state)
    except Exception as exc:
        print("CINEMA_CATALOG_ERROR",type(exc).__name__,flush=True)
        return page("Каталог временно недоступен",[tile("Повторить","",dest(view="results")),tile("Фильтры","",dest(view="filters"),layout="6,0,6,3")])
    title=("Новинки" if new else "Каталог")+" · "+("Сериалы" if kind=="tv" else "Фильмы")
    nav=[{"title":"Фильтры","action":dest(view="filters")},
         {"title":"Фильмы" if kind=="tv" else "Сериалы","action":dest(kind="movie" if kind=="tv" else "tv",page=1)},
         {"title":"Главное меню","action":screen("content.json")}]
    if state['page']>1:nav.append({"title":"Предыдущая страница каталога","action":dest(page=state['page']-1)})
    if state['page']<min(total,5000):nav.append({"title":"Следующая страница каталога","action":dest(page=state['page']+1)})
    note="Год при выборе страны и минимальный рейтинг фильтруют текущую страницу." if local_filter else ""
    if not movies:
        items=[tile("Изменить фильтры","",dest(view="filters")),tile("Новый поиск","",search_action(),layout="6,0,6,3")]
        if state['page']<min(total,5000):items.append(tile("Следующая страница","",dest(page=state['page']+1),layout="0,3,12,2"))
        return page(title,items,(note+" Нет результатов.").strip())
    return result_page(title,movies,note,nav)


def movie_page(key,head=False,prefetch=True):
    movie=catalog.lookup(key)
    if not head:print("MSX_UI_MOVIE found="+str(bool(movie)),flush=True)
    back=tile("Новый поиск","",search_action(),layout="0,4,12,2")
    if not movie:return page("Карточка устарела",[back])
    if movie.page and not movie.streams:
        serial="/serial/" in movie.page
        # Card GET begins preparation; it never selects or starts playback.
        if prefetch and not head and not serial:
            ensure_job(key,movie,0,0,reuse=True)
        detail=({'poster':movie.poster,'description':'','genre':'','year':movie.year,'info':movie.info} if head else cinema.details(movie))
        action=link(key)
        poster={"type":"default","layout":"0,0,4,6","imageFiller":"fit","imageOverlay":0,"color":"#101c2c","round":True,"action":action}
        if detail['poster']:poster['image']=detail['poster']
        else:poster['icon']='movie'
        meta={"type":"space","layout":"4,0,8,1","color":"#132438","headline":" · ".join(filter(None,[detail['year'],detail['genre']])),"title":"{col:"+cinema.ACCENT+"}"+detail['info']+"{col}"}
        summary={"type":"space","layout":"4,1,8,3","color":"#132438","text":"{txt:msx-white:"+detail['description']+"}"} if detail['description'] else {"type":"space","layout":"4,1,8,3","color":"#132438"}
        play={"type":"default","layout":"4,5,8,1","headline":"Сезоны и серии" if serial else "Смотреть","image":cinema.icon_url(BASE,"play-circle"),"imageWidth":1,"imageFiller":"fit","centration":"text","alignment":"text-center","color":cinema.PRIMARY,"wrapperColor":cinema.PRIMARY,"focus":True,"action":action}
        items=[poster,meta,summary,cinema.control(BASE,"4,4,4,1","Поиск","search",search_action()),cinema.control(BASE,"8,4,4,1","Каталог","catalog",screen("catalog.json")),play]
        return explicit_page(movie.title,items)
    if movie.streams:
        options=quality_options(movie.streams)
        if len(options)==1:
            i,label=options[0]
            return page(movie.title,[tile("Смотреть",label,screen(f"stream-{key}-{i}.json"),layout="0,0,12,3",focus=True),back])
        items=[tile(label,"",screen(f"stream-{key}-{i}.json"),layout=f"{4*(n%3)},{n//3},4,1") for n,(i,label) in enumerate(options)]
        return page(movie.title,items+[back],"Выберите качество")
    return page(movie.title,[back])


def quality_options(values):
    """Expose concrete qualities, preserving the original HLS option indices."""
    explicit=[(i,v[0]) for i,v in enumerate(values) if v[0].strip().casefold()!="авто"]
    return explicit or ([(0,"Исходное качество")] if values else [])


def playback_tile(movie,label,url,season=0,episode=0):
    """Keep the native HLS URL; explicitly label and stop the MSX player on exit."""
    title=catalog.clean(movie.title,120) or "Видео"
    if season:title+=f" · Сезон {season}"
    if episode:title+=f" · Серия {episode}"
    return tile("Воспроизвести",label,"video:"+url,layout="0,0,12,3",playerLabel=title,focus=True,execute=True,
        properties={"trigger:back":"player:stop","trigger:background":"player:stop",
                    "button:content:icon":"pageview","button:content:action":"player:stop"})


def stream_page(key,index):
    movie=catalog.lookup(key)
    if not movie or not 0<=index<len(movie.streams):
        return page("Поток не найден",[tile("Новый поиск","",search_action())])
    label=movie.streams[index][0]
    if label.strip().casefold()=="авто":label="Исходное качество"
    items=[playback_tile(movie,label,movie.streams[index][1])]
    if len(quality_options(movie.streams))>1:
        items.append(tile("Выбрать другое качество","",screen("movie-"+key+".json"),layout="0,3,12,2"))
    return page(movie.title+" — "+label,items)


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

def ensure_job(key,movie,season,episode,reuse=False):
    """Start at most one Chromium worker; reuse fresh preparation for this film."""
    with JOB_LOCK:
        for j in reversed(JOBS.values()):
            if (key,season,episode)!=(j["key"],j["season"],j["episode"]):
                continue
            if j["running"]:
                return j["id"]
            if (reuse and "error" not in j and j.get("data",(None,))[0]=="streams"
                    and j["data"][1] and time.monotonic()-j["done"]<STREAM_TTL):
                return j["id"]
            break
        if any(j["running"] for j in JOBS.values()):
            return None
        while len(JOBS)>=12:del JOBS[next(iter(JOBS))]
        ident=secrets.token_urlsafe(16)
        j=dict(movie=movie,key=key,season=season,episode=episode,id=ident,running=True,event=threading.Event(),stage="Запуск Chromium",started=time.monotonic())
        JOBS[ident]=j
        threading.Thread(target=worker,args=(j,),daemon=True).start()
        return ident

def pick(key,season,episode,head=False):
    m=catalog.lookup(key)
    if not m or not m.page or (episode and not season) or (season and '/serial/' not in m.page):
        return page("Выберите фильм заново",[tile("Поиск","",search_action())])
    if head:return {}
    ident=ensure_job(key,m,season,episode,reuse="/serial/" not in m.page)
    if not ident:
        return page("Уже загружается другой фильм",[tile("Повторить","",link(key,season,episode))])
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
        if time.monotonic()-j['done']>=STREAM_TTL:return page(title,[retry],"Обновите ссылку")
        options=quality_options(values)
        if not options:return page(title,[retry],"Нет доступных вариантов качества")
        if len(options)==1:
            return output("select",ident,options[0][0],False)
        items=[{"title":label,"action":"content:"+protected_url(f"select-{ident}-{i}.json")} for i,label in options]
        hint="Выберите качество"
    else:
        seasons=kind=='seasons'
        items=[{"title":("Сезон " if seasons else "Серия ")+str(n),
                "action":link(key,n,0) if seasons else link(key,s,n)} for n in values]
        hint="Выберите сезон" if seasons else "Выберите серию"
    return cinema.decorate({"type":"pages","headline":title,"hint":hint,"template":{"type":"default","layout":"0,0,4,2"},"items":items},BASE)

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
        if time.monotonic()-j['done']>=STREAM_TTL:
            return page(j["movie"].title,[tile("Повторить","",link(j["key"],j["season"],j["episode"]))],"Обновите ссылку") if op=='select' else {"error":"Обновите ссылку"}
        if op=='select':
            if not head:j.setdefault('selected',set()).add(index)
            target=protected_url(f"single-{ident}-{index}.m3u8")
            print("MSX_QUALITY",index,flush=True)
            if label.strip().casefold()=="авто":label="Исходное качество"
            items=[playback_tile(j["movie"],label,target,j.get("season",0),j.get("episode",0))]
            if len(quality_options(j["data"][1]))>1:
                items.append(tile("Сменить качество","","content:"+status_url(ident),layout="0,3,12,2"))
            return page(j["movie"].title+" · "+label,items)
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
        if path == "/ui/backdrop.svg":
            return self.reply(cinema.BACKDROP,head=head,mime="image/svg+xml")
        icon=re.fullmatch(r"/ui/icon/([a-z-]+)\.svg",path)
        if icon:
            value=cinema.icon_svg(icon[1])
            return self.reply(value,head=head,mime="image/svg+xml") if value else self.reply({"error":"Not found"},404,head)
        if path == "/healthz":
            return self.reply({"status":"ok", "mode":"catalog-hls", "version":VERSION,
                "active":True, "browser_key_configured":KEY_READY, "playwright_installed":CLIENT_READY,
                "github_bridge":False, "search":True}, head=head)
        if path in ("/", "/msx/start.json", "/msx/entry.json", "/msx/unlock"):
            if path in ("/", "/msx/start.json"):
                return self.reply({"name":"Dōruwa • Кинотеатр", "version":VERSION,
                    "parameter":"content:" + protected_url("content.json?v="+VERSION)}, head=head)
            return self.reply(content(head), head=head)
        parts = path.split("/")
        if len(parts) != 4 or parts[1] != "t" or not parts[2].isascii() or not hmac.compare_digest(parts[2], TOKEN):
            return self.reply({"error":"Not found"}, 404, head)
        action = parts[3]
        if action=="last.json" and self.headers.get("Host")=="127.0.0.1:18081" and self.headers.get("X-Local-View")=="1":
            with JOB_LOCK:
                j=next(reversed(JOBS.values()),None)
                if j and not j["running"] and j.get("data",(None,))[0]=="streams" and time.monotonic()-j["done"]<100:
                    options=quality_options(j["data"][1])
                    if not head:j.setdefault("selected",set()).update(i for i,_ in options)
                    return self.reply({"title":j["movie"].title,"season":j["season"],"episode":j["episode"],
                        "links":[{"quality":label,"url":protected_url(f"single-{j['id']}-{i}.m3u8")} for i,label in options]},head=head)
                return self.reply({"error":"Нет свежих ссылок"},head=head)
        if action == "start.json":
            return self.reply({"name":"Dōruwa • Кинотеатр", "version":VERSION,
                               "parameter":"content:" + protected_url("content.json?v="+VERSION)}, head=head)
        if action == "content.json":
            if not head:print("MSX_UI_HOME",flush=True)
            return self.reply(content(head), head=head)
        if action == "search.json":
            params=parse_qs(url.query)
            return self.reply(search_results("Поиск",[]) if head else search_page(params.get("input",[""])[0],params.get("sort",["relevance"])[0]),head=head)
        if action in ("catalog.json","new.json"):
            return self.reply(catalog_view(parse_qs(url.query,keep_blank_values=True),new=action=="new.json",head=head),head=head)
        if action == "library.json":
            return self.reply(result_page("Доступные HLS",catalog.local_library()),head=head)
        match = re.fullmatch(r"movie-([A-Za-z0-9_-]{22})\.json",action)
        if match:
            return self.reply(movie_page(match[1],head,prefetch=parse_qs(url.query).get("prefetch",["1"])[0]!="0"),head=head)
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
cat > "$stage/cinema.py" <<'END_FILE'
"""Cinema theme restored from doluev/search vps-v2 (9ba9ee6).
Only metadata and MSX presentation: no player requests or media relay.
"""
from datetime import date
from html.parser import HTMLParser
from urllib.parse import urljoin, urlsplit, parse_qs, urlencode
from urllib.request import build_opener, Request
import json
import re
import threading
import time

import catalog

ACCENT = '#42E4D2'
ACTIVE = '#183F47'
PANEL = '#24354a'
CARD = '#202d3f'
PRIMARY = '#146c69'
# Original Doruwa line art from the user's vps-v2 branch.
UI_ICONS = {
    'catalog': '<rect x="8" y="8" width="20" height="20" rx="3"/><rect x="36" y="8" width="20" height="20" rx="3"/><rect x="8" y="36" width="20" height="20" rx="3"/><rect x="36" y="36" width="20" height="20" rx="3"/>',
    'search': '<circle cx="27" cy="27" r="13"/><path d="M37 37l13 13"/>',
    'new-releases': '<path d="M32 7l5.6 16.4L54 29l-16.4 5.6L32 51l-5.6-16.4L10 29l16.4-5.6z"/><path d="M51 7v12m-6-6h12"/>',
    'play-circle': '<circle cx="32" cy="32" r="23"/><path d="M26 20l18 12-18 12z"/>',
    'bookmark': '<path d="M17 10h30v44L32 43 17 54z"/>',
    'star': '<path d="M32 7l8 17 19 3-14 13 3 19-16-9-16 9 3-19L5 27l19-3z"/>',
    'history': '<path d="M9 29a23 23 0 1 1 7 19M9 12v17h17M32 19v14l10 6"/>',
    'settings': '<circle cx="32" cy="32" r="8"/><path d="M27 8h10l2 8 7 4 8-2 5 9-6 6v7l6 6-5 9-8-2-7 4-2 7H27l-2-7-7-4-8 2-5-9 6-6v-7l-6-6 5-9 8 2 7-4z" transform="translate(4 -1) scale(.88)"/>',
    'tv': '<rect x="7" y="12" width="50" height="35" rx="5"/><path d="M24 55h16M32 47v8"/>',
    'build': '<path d="M37 8a13 13 0 0 0-14 17L9 39a8 8 0 0 0 11 11l14-14A13 13 0 0 0 51 22l-9 9-9-9z"/>',
    'language': '<circle cx="32" cy="32" r="23"/><ellipse cx="32" cy="32" rx="11" ry="23"/><path d="M9 32h46M14 20h36M14 44h36"/>',
}
BACKDROP = '<svg xmlns="http://www.w3.org/2000/svg" width="1920" height="1080" viewBox="0 0 1920 1080"><defs><linearGradient id="base" x2="1" y2="1"><stop stop-color="#08111f"/><stop offset="1" stop-color="#101c2c"/></linearGradient><radialGradient id="glow"><stop stop-color="#184d55" stop-opacity=".85"/><stop offset="1" stop-color="#184d55" stop-opacity="0"/></radialGradient></defs><rect width="1920" height="1080" fill="url(#base)"/><ellipse cx="1450" cy="210" rx="840" ry="600" fill="url(#glow)"/></svg>'

def icon_svg(name):
    active = name.endswith('-active')
    drawing = UI_ICONS.get(name.removesuffix('-active'))
    if drawing is None: return None
    return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" fill="none" stroke="'+(ACCENT if active else '#E2F3F4')+'" stroke-width="3.5" stroke-linecap="round" stroke-linejoin="round">'+drawing+'</svg>'

def icon_url(base, name, active=False):
    return base+'/ui/icon/'+name+('-active' if active else '')+'.svg'

def backdrop(base): return base+'/ui/backdrop.svg'

def decorate(data,base):
    data.setdefault('background',backdrop(base))
    data.setdefault('transparent',False)
    # The catalog keys are short-lived; never reuse an old page after restart.
    data.setdefault('cache',False)
    data.setdefault('reuse',False)
    if 'template' in data:
        data['template'].setdefault('color',CARD)
        data['template'].setdefault('round',True)
    return data

def control(base,layout,title,icon,action,color=PANEL):
    # Use a normal MSX content item, exactly as with the working 2.0.5 actions.
    return {'type':'default','layout':layout,'title':title,'color':color,
            'image':icon_url(base,icon),'imageWidth':0.8,'imageFiller':'fit',
            'imageOverlay':0,'round':True,'action':action}

def focus_style(items,base):
    # Do not execute actions on focus. Standard MSX selection is sufficient;
    # in particular do not reuse IDs across pages or update another page.
    for item in items:
        item.pop('id',None)
        selection=item.get('selection')
        if isinstance(selection,dict):
            selection.pop('action',None);selection.pop('data',None)
    return items


def year_of(movie):
    match=re.search(r'(?:19|20)\d{2}',movie.year or '')
    return match.group() if match else ''

def rating_of(movie):
    for value in (movie.info or '').split(' · ')[::-1]:
        if re.fullmatch(r'\d{1,2}(?:[.,]\d+)?',value.strip()):
            score=float(value.replace(',','.'))
            if 0<=score<=10:return score
    return 0.0

def footer(movie):
    parts=[movie.year,movie.info]
    if movie.playable and not movie.info: parts.append('HLS')
    if '/serial/' in movie.page: parts.append('Сериал')
    return ' · '.join(x for x in parts if x)

def poster_card(base,movie,dest,layout):
    item={'type':'separate','layout':layout,'title':movie.title,'titleFooter':footer(movie),
          'color':CARD,'imageFiller':'fit','imageOverlay':0,'imagePreload':False,'round':True,
          'selection':{'headline':movie.title,'background':backdrop(base)},'action':dest}
    if movie.poster:item['image']=movie.poster
    else:item['icon']='movie' if '/serial/' not in movie.page else 'tv'
    return item

def poster_pages(base,movies,dest):
    """Exactly ten portrait cards per full results page; 12x6 MSX grid."""
    return [{'items':[poster_card(base,m,dest(m),f'{1+2*(i%5)},{3*(i//5)},2,3') for i,m in enumerate(movies[n:n+10])]}
            for n in range(0,len(movies),10)]

# Catalog HTML and JSON-LD metadata, not media requests. Cache and limit work on this small VPS.
_cache={}
_lock=threading.RLock()
_slots=threading.BoundedSemaphore(2)

def html(url):
    if not catalog.site_url(url): raise ValueError('not catalog URL')
    req=Request(url,headers={'User-Agent':'Mozilla/5.0','Accept':'text/html'})
    with build_opener(catalog.SameSiteRedirect()).open(req,timeout=5) as r:
        if not catalog.site_url(r.geturl()) or 'html' not in r.headers.get('Content-Type','').lower():
            raise ValueError('unexpected catalog response')
        data=r.read(catalog.MAX_HTML+1)
        if len(data)>catalog.MAX_HTML:raise ValueError('catalog response too large')
        return data.decode(r.headers.get_content_charset() or 'utf-8',errors='replace')

def cached(key,load,ttl=180):
    now=time.monotonic()
    with _lock:old=_cache.get(key)
    if old and now-old[0]<ttl:return old[1]
    if not _slots.acquire(blocking=False):
        if old:return old[1]
        raise RuntimeError('metadata busy')
    try:
        try:result=load()
        except Exception:
            if old and now-old[0]<3600:return old[1]
            raise
        with _lock:
            while len(_cache)>=96:_cache.pop(next(iter(_cache)))
            _cache[key]=(time.monotonic(),result)
        return result
    finally:_slots.release()

class PageLinks(HTMLParser):
    def __init__(self):super().__init__();self.pages=set()
    def handle_starttag(self,tag,attrs):
        if tag!='a':return
        href=dict(attrs).get('href','')
        try:
            u=urljoin(catalog.SITE+'/',href);p=urlsplit(u)
            if not catalog.site_url(u):return
            if not re.fullmatch(r'/(films|serials)(?:/[a-z0-9-]+)?',p.path):return
            self.pages.update(int(n) for n in parse_qs(p.query).get('page',[]) if n.isdecimal() and len(n)<=5)
        except (ValueError,TypeError):pass

def card_list(url):
    def load():
        body=html(url);p=catalog.Cards();p.feed(body);p.close()
        links=PageLinks();links.feed(body);links.close()
        return p.items,max(links.pages,default=1)
    return cached(('cards',url),load)

def home_movies():
    try:
        movies,_=card_list(catalog.SITE+'/')
        if movies:return movies[:10],''
    except Exception as exc:print('CINEMA_HOME_METADATA',type(exc).__name__,flush=True)
    return catalog.local_library()[:10],'Каталог временно недоступен.'

COUNTRIES={'':'Любая','rus':'Россия','usa':'США','gbr':'Великобритания','fra':'Франция',
           'deu':'Германия','nld':'Нидерланды','jpn':'Япония','kor':'Южная Корея',
           'ind':'Индия','chn':'Китай'}
SORTS={'new':'Новинки','year':'По году','rating':'По рейтингу','popular':'Популярные'}
SITE_SORT={'new':'','year':'year','rating':'rating','popular':'viewed_week'}

def parse_state(params):
    def one(name,default=''):
        value=params.get(name,default)
        if isinstance(value,list):value=value[0] if value else default
        return value if isinstance(value,str) else default
    kind=one('kind','movie');kind=kind if kind in ('movie','tv') else 'movie'
    year=one('year');year=year if re.fullmatch(r'(?:19|20)\d{2}',year) and 1900<=int(year)<=date.today().year+1 else ''
    country=one('country');country=country if country in COUNTRIES else ''
    rating=one('rating');rating=rating if rating in ('','6','7','8','9') else ''
    sort=one('sort','new');sort=sort if sort in SORTS else 'new'
    pg=one('page','1');pg=int(pg) if pg.isdecimal() and len(pg)<=4 else 1
    view=one('view','filters');view=view if view in ('filters','results','year','country','rating','sort') else 'filters'
    return dict(kind=kind,year=year,country=country,rating=rating,sort=sort,page=max(1,min(5000,pg)),view=view)

def browse(state):
    # The source exposes /films/2010 and /films/usa, but not a combined path.
    # With both year and country, apply year locally and label it as such.
    path='/serials' if state['kind']=='tv' else '/films'
    if state['country']:path+='/'+state['country']
    elif state['year']:path+='/'+state['year']
    params={'page':state['page']}
    if SITE_SORT[state['sort']]:params['sort']=SITE_SORT[state['sort']]
    movies,total=card_list(catalog.SITE+path+'?'+urlencode(params))
    movies=[m for m in movies if ('/serial/' in m.page)==(state['kind']=='tv')]
    local_filter=bool(state['rating'] or state['country'] and state['year'])
    if state['country'] and state['year']:movies=[m for m in movies if year_of(m)==state['year']]
    if state['rating']:movies=[m for m in movies if rating_of(m)>=int(state['rating'])]
    return movies,max(1,total),local_filter

class DetailsParser(HTMLParser):
    def __init__(self):super().__init__();self.in_ld=False;self.buf=[];self.records=[];self.meta={}
    def handle_starttag(self,tag,attrs):
        a=dict(attrs)
        if tag=='meta' and a.get('content'):
            key=a.get('property') or a.get('name')
            if key in ('og:image','og:description','description'):self.meta[key]=a['content']
        if tag=='script' and a.get('type')=='application/ld+json':self.in_ld=True;self.buf=[]
    def handle_data(self,data):
        if self.in_ld and sum(map(len,self.buf))<131072:self.buf.append(data)
    def handle_endtag(self,tag):
        if tag=='script' and self.in_ld:
            self.in_ld=False
            try:self.records.append(json.loads(''.join(self.buf)))
            except (ValueError,TypeError):pass

def metadata_records(value):
    if isinstance(value,list):
        for x in value[:100]:yield from metadata_records(x)
    elif isinstance(value,dict):
        kind=value.get('@type',[])
        kinds=kind if isinstance(kind,list) else [kind]
        if any(x in ('Movie','TVSeries','TVSeason','TVEpisode') for x in kinds):yield value
        if '@graph' in value:yield from metadata_records(value['@graph'])

def plain(value,n):
    if not isinstance(value,str):return ''
    return catalog.clean(re.sub(r'<[^>]*>',' ',value),n)

def details(movie):
    default={'poster':movie.poster,'description':'','genre':'','year':movie.year,'info':movie.info}
    if not movie.page or catalog.film_url(movie.page)!=movie.page:return default
    def load():
        p=DetailsParser();p.feed(html(movie.page));p.close()
        rec=next((x for row in p.records for x in metadata_records(row) if catalog.norm(str(x.get('name','')))==catalog.norm(movie.title)),{})
        genre=rec.get('genre',[]);genre=genre if isinstance(genre,list) else [genre]
        image=rec.get('image') or p.meta.get('og:image','')
        if isinstance(image,list):image=next((x for x in image if isinstance(x,str)),'')
        if isinstance(image,dict):image=image.get('url','')
        image=catalog.https_url(urljoin(catalog.SITE+'/',image)) if isinstance(image,str) and image else None
        return {'poster':image or movie.poster,
                'description':plain(rec.get('description') or p.meta.get('og:description') or p.meta.get('description'),630),
                'genre':catalog.clean(' · '.join(x for x in genre if isinstance(x,str)),100),
                'year':plain(rec.get('datePublished'),12) or movie.year,'info':movie.info}
    try:return cached(('detail',movie.page),load,ttl=900)
    except Exception as exc:
        print('CINEMA_DETAIL_METADATA',type(exc).__name__,flush=True);return default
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
def items_of(data):
    if 'template' in data and isinstance(data.get('items'),list):
        assert 'pages' not in data
        return data['items']
    assert 'items' not in data and isinstance(data.get('pages'),list)
    return [item for p in data['pages'] for item in p['items']]
def follow(item):
    action=item['action']
    if not action.startswith('content:'):raise ValueError('no content action')
    return get(action[8:])
def check():
    start=get(base+'/msx/start.json')
    assert start['version']=='2.0.9'
    menu=follow({'action':start['parameter']})
    assert menu['headline']=='Кинотеатр'
    assert 'search.json?' in items_of(menu)[0]['action']
    assert menu.get('background','').endswith('/ui/backdrop.svg')
    print('MSX_MENU=OK',flush=True)
    q=items_of(menu)[0]['action'].split('interaction:',1)[1].split('|')[0].replace('{INPUT}',urllib.parse.quote('Синтел'))
    results=get(q)
    assert isinstance(results.get('template'),dict) and isinstance(results.get('items'),list) and 'pages' not in results
    print("MSX_SEARCH=OK CARDS="+str(len(items_of(results))),flush=True)
    card=next(x for x in items_of(results) if x['title']=='Синтел')
    detail=get(card['action'][8:]+'?prefetch=0')
    assert 'items' not in detail and detail.get('pages')
    play=next(x for x in items_of(detail) if x.get('headline')=='Смотреть')
    assert '/pick-' in play['action']
    print('MSX_CARD=OK',flush=True)
    if 'live' not in sys.argv:return
    page=follow(play)
    for _ in range(14):
        first=page['items'][0]
        if first['title']!='Обновить':break
        print("MSX_WAIT="+first['titleFooter'],flush=True)
        page=follow(first)
    if page['hint']=='Выберите качество':
        assert all(x['title']!='Авто' for x in page['items'])
        selected=follow(page['items'][0])
    elif page.get('items') and page['items'][0]['action'].startswith('video:'):
        selected=page
    else:
        print('HLS_FAIL='+page.get('hint','unknown'))
        return
    item=selected['items'][0]
    assert item['action'].startswith('video:https://')
    assert item.get('focus') is True and item.get('execute') is True
    assert item.get('playerLabel')=='Синтел'
    assert item.get('properties',{}).get('trigger:back')=='player:stop'
    assert item.get('properties',{}).get('trigger:background')=='player:stop'
    print('MSX_PLAYER_PARAMS=OK',flush=True)
    target=item['action'][6:]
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
curl -fsS --max-time 6 --connect-to "$host:9444:127.0.0.1:9444" "https://$host:9444/msx/start.json" | python3 -c 'import json,sys;assert json.load(sys.stdin)["version"]=="2.0.9"'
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

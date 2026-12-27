#!/bin/bash
set -Eeuo pipefail
umask 077
[ "$(id -u)" -eq 0 ] || { echo "Run as root";exit 1; }
d=/opt/doruwa-msx/current
s=doruwa-msx.service
py=/opt/doruwa-sintel-vps-test/venv/bin/python
[ -x "$py" ] && [ -f "$d/msx_app.py" ] && [ -f "$d/player.py" ] && [ -f "$d/check.py" ] || { echo "Existing Doruwa MSX or runtime not found";exit 1; }
grep -Eq '^VERSION = "2\.0\.[567]"$' "$d/msx_app.py" || { echo "Expected MSX 2.0.5, 2.0.6 or 2.0.7; no changes made";exit 1; }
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
VERSION = "2.0.7"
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


def movie_page(key,head=False):
    movie=catalog.lookup(key)
    if not head:print("MSX_UI_MOVIE found="+str(bool(movie)),flush=True)
    back=tile("Новый поиск","",search_action(),layout="0,4,12,2")
    if not movie:return page("Карточка устарела",[back])
    if movie.page and not movie.streams:
        serial="/serial/" in movie.page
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
        items=[tile(label,"Выбрать качество",screen(f"stream-{key}-{i}.json"),layout=f"{4*(i%3)},{i//3},4,1") for i,(label,_) in enumerate(movie.streams)]
        return page(movie.title,items+[back],"Выберите качество")
    return page(movie.title,[back])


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
                    if not head:j.setdefault("selected",set()).update(range(len(j["data"][1])))
                    return self.reply({"title":j["movie"].title,"season":j["season"],"episode":j["episode"],
                        "links":[{"quality":v[0],"url":protected_url(f"single-{j['id']}-{i}.m3u8")} for i,v in enumerate(j["data"][1])]},head=head)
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
            return self.reply(movie_page(match[1],head),head=head)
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
cat > "$stage/cinema.py" <<'END_cinema_py'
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
END_cinema_py
cat > "$stage/check.py" <<'END_check_py'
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
    assert start['version']=='2.0.7'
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
    detail=follow(card)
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
        self.assertEqual(start['version'],'2.0.7')
        with patch.object(app.cinema,'home_movies',return_value=(catalog.local_library(),"")):
            home=self.data(start['parameter'][8:])
        self.assertEqual(home['headline'],'Кинотеатр')
        first=home['pages'][0]['items'][0]
        self.assertEqual(first['title'],'RU')
        self.assertIn('search.json?input={INPUT}',first['action'])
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
cat > "$stage/test_cinema.py" <<'END_test_cinema_py'
"""Exercise the complete MSX UI and metadata paths with fixtures, no media downloads."""
import unittest,json,re,xml.etree.ElementTree as ET
from urllib.parse import urlsplit,parse_qs
from unittest.mock import patch
from test_hls import app,catalog
import cinema

def movie(i,kind='film',year=2020,rating='7.4'):
    return catalog.Movie('Фильм '+str(i),f'{year}, HDRip',rating,
        f'https://kinovod.xyz/storage/poster{i}.jpg',f'https://kinovod.xyz/{kind}/{100+i}-test')
MOVIES=[movie(i,year=2020+i%5,rating=str(6+i%4)) for i in range(12)]

def visible_items(data):
    if 'template' in data and isinstance(data.get('items'),list):
        if 'pages' in data:raise AssertionError('ambiguous content format')
        return data['items']
    if 'items' in data:raise AssertionError('MSX ignores root items with no template')
    if isinstance(data.get('pages'),list):return [item for pg in data['pages'] for item in pg['items']]
    raise AssertionError('not an MSX content object')

def layout_ok(items):
    occupied=set()
    for item in items:
        x,y,w,h=map(int,item['layout'].split(','))
        if x<0 or y<0 or w<1 or h<1 or x+w>12 or y+h>6:return False
        cells={(a,b) for a in range(x,x+w) for b in range(y,y+h)}
        if occupied&cells:return False
        occupied|=cells
    return True

class CinemaTests(unittest.TestCase):
    def setUp(self):
        cinema._cache.clear();app.JOBS.clear();catalog.MOVIES.clear()
    def test_home_two_pages_ten_real_posters(self):
        with patch.object(cinema,'home_movies',return_value=(MOVIES[:10],'')):
            data=app.content()
        self.assertEqual(data['headline'],'Кинотеатр')
        self.assertEqual(len(data['pages']),2)
        seen=[]
        for pg in data['pages']:
            items=pg['items'];self.assertTrue(layout_ok(items))
            self.assertEqual([x['title'] for x in items[:4]],['RU','ENG','Новинки','Каталог'])
            self.assertIn('|default|ru|',items[0]['action'])
            self.assertIn('|default|en|',items[1]['action'])
            posters=[x for x in items if x['type']=='separate']
            self.assertEqual(len(posters),5)
            seen.extend(x['title'] for x in posters)
            self.assertTrue(all('id' not in x for x in items))
            self.assertTrue(all('action' not in x.get('selection',{}) for x in items))
            self.assertNotIn('action',pg)
        self.assertEqual(len(set(seen)),10)
    def test_poster_grid_no_overlap(self):
        data=app.result_page('Каталог',MOVIES)
        self.assertEqual([len(x['items']) for x in data['pages']],[10,2])
        for pg in data['pages']:
            self.assertTrue(layout_ok(pg['items']))
            for i in pg['items']:self.assertEqual(i['imageFiller'],'fit')
    def test_metadata_browse_filters_and_pagination(self):
        movies=[movie(1,year=2020,rating='8.1'),movie(2,year=2019,rating='9'),movie(3,year=2020,rating='6'),movie(4,kind='serial',year=2020,rating='8')]
        state=cinema.parse_state({'kind':['movie'],'country':['usa'],'year':['2020'],'rating':['8'],'sort':['rating'],'page':['2'],'view':['results']})
        with patch.object(cinema,'card_list',return_value=(movies,12)) as get:
            result,total,local=cinema.browse(state)
        self.assertEqual([m.title for m in result],[movies[0].title]);self.assertEqual(total,12);self.assertTrue(local)
        get.assert_called_once_with('https://kinovod.xyz/films/usa?page=2&sort=rating')
    def test_year_only_is_upstream_filter(self):
        state=cinema.parse_state({'kind':'tv','year':'2010','view':'results'})
        with patch.object(cinema,'card_list',return_value=([],1)) as get:
            cinema.browse(state)
        get.assert_called_once_with('https://kinovod.xyz/serials/2010?page=1')
    def test_catalog_menu_and_filter_links(self):
        data=app.catalog_view({});self.assertTrue(layout_ok(visible_items(data)))
        country=next(i for i in visible_items(data) if i['title'].startswith('Страна'))
        params=parse_qs(urlsplit(country['action'][8:]).query,keep_blank_values=True)
        self.assertEqual(params['view'],['country'])
        countries=app.catalog_view(params);choice=next(i for i in countries['items'] if i['title']=='США')
        params=parse_qs(urlsplit(choice['action'][8:]).query,keep_blank_values=True)
        self.assertEqual(params['country'],['usa']);self.assertEqual(params['view'],['filters'])
    def test_catalog_next_uses_same_filters(self):
        with patch.object(cinema,'browse',return_value=(MOVIES,3,True)):
            data=app.catalog_view({'view':'results','country':'usa','year':'2020','rating':'7','page':'2'})
        next_=next(x for x in data['options']['items'] if x['title'].startswith('Следующая'))
        p=parse_qs(urlsplit(next_['action'][8:]).query)
        self.assertEqual(p['country'],['usa']);self.assertEqual(p['year'],['2020']);self.assertEqual(p['rating'],['7']);self.assertEqual(p['page'],['3'])
        self.assertIn('текущую страницу',data['hint'])
    def test_invalid_queries_are_not_used_as_paths(self):
        s=cinema.parse_state({'kind':'../../x','country':'../../x','year':'x','rating':'999','page':'999999999','sort':'../../x'})
        self.assertEqual(s['kind'],'movie');self.assertEqual(s['country'],'');self.assertEqual(s['page'],1);self.assertEqual(s['sort'],'new')
    def test_details_card_preserves_hls_action(self):
        m=movie(1);key=catalog.register(m)
        html='<script type="application/ld+json">'+json.dumps({'@type':'Movie','name':m.title,'description':'Тестовое описание','genre':['Драма'],'image':'/storage/large.jpg','datePublished':'2020'},ensure_ascii=False)+'</script>'
        with patch.object(cinema,'html',return_value=html):
            data=app.movie_page(key)
        self.assertTrue(layout_ok(visible_items(data)))
        self.assertEqual(visible_items(data)[0]['image'],'https://kinovod.xyz/storage/large.jpg')
        self.assertIn('Тестовое описание',json.dumps(data,ensure_ascii=False))
        cta=visible_items(data)[-1];self.assertEqual(cta['headline'],'Смотреть')
        self.assertIn('/pick-'+key+'-0-0.json',cta['action'])
        self.assertEqual(cta['color'],cinema.PRIMARY)
    def test_series_link_unchanged(self):
        m=movie(2,kind='serial');key=catalog.register(m)
        with patch.object(cinema,'html',side_effect=TimeoutError):data=app.movie_page(key)
        self.assertEqual(visible_items(data)[-1]['headline'],'Сезоны и серии')
        self.assertIn('/pick-'+key+'-0-0.json',visible_items(data)[-1]['action'])
    def test_assets_xml_and_color(self):
        ET.fromstring(cinema.BACKDROP)
        for name in cinema.UI_ICONS:
            ET.fromstring(cinema.icon_svg(name));ET.fromstring(cinema.icon_svg(name+'-active'))
            self.assertIn(cinema.ACCENT,cinema.icon_svg(name+'-active'))
        self.assertIsNone(cinema.icon_svg('unknown'))
    def test_card_list_pagination(self):
        html='<li class="item"><div class="title"><a href="/film/123-test">Тестовый фильм</a></div><div class="poster"><img src="/storage/poster.jpg"></div><span class="year">2020, HDRip</span><span class="rating">7.5</span></li><a href="/films?page=12">12</a>'
        with patch.object(cinema,'html',return_value=html) as fetch:
            rows,total=cinema.card_list('https://kinovod.xyz/films')
            self.assertEqual(cinema.card_list('https://kinovod.xyz/films'),(rows,total))
        self.assertEqual(rows[0].title,'Тестовый фильм');self.assertEqual(total,12);fetch.assert_called_once()
    def test_home_fallback_still_navigable(self):
        with patch.object(cinema,'card_list',side_effect=TimeoutError):
            data=app.content()
        self.assertTrue(data['pages'][0]['items'][0]['action'].startswith('content:request:interaction:'))
        self.assertIn('недоступен',data['hint'])
    def test_search_filter_uses_existing_search(self):
        with patch.object(catalog,'search',return_value=(MOVIES[:10],'')) as search:
            data=app.search_page('Тест','year')
        search.assert_called_once_with('Тест')
        self.assertEqual(len(data['items']),10)
        self.assertIn('template',data);self.assertNotIn('pages',data)
        self.assertEqual(data['items'][0]['title'],'Фильм 9')
        self.assertTrue(data['options']['items'])

class CinemaHTTP(unittest.TestCase):
    def setUp(self):
        import threading
        self.server=app.ThreadingHTTPServer(('127.0.0.1',0),app.Handler)
        threading.Thread(target=self.server.serve_forever,daemon=True).start()
    def tearDown(self):
        self.server.shutdown();self.server.server_close()
    def get(self,path):
        import urllib.request
        with urllib.request.urlopen(f'http://127.0.0.1:{self.server.server_port}'+path,timeout=3) as r:
            return r.headers,r.read()
    def test_icons_and_backdrop_over_http(self):
        for path in ('/ui/icon/catalog-active.svg','/ui/backdrop.svg'):
            h,data=self.get(path);self.assertEqual(h.get_content_type(),'image/svg+xml');ET.fromstring(data)
    def test_catalog_route(self):
        with patch.object(cinema,'browse',return_value=(MOVIES,1,False)):
            _,raw=self.get('/t/'+app.TOKEN+'/catalog.json?view=results&kind=movie')
        data=json.loads(raw);self.assertEqual(len(data['pages'][0]['items']),10)
    def test_search_route_and_details(self):
        with patch.object(catalog,'search',return_value=(MOVIES[:1],'')):
            _,raw=self.get('/t/'+app.TOKEN+'/search.json?input=test')
        result=json.loads(raw);self.assertIn('template',result);self.assertNotIn('pages',result)
        item=result['items'][0]
        dest=urlsplit(item['action'][8:]).path
        with patch.object(cinema,'html',side_effect=TimeoutError):_,raw=self.get(dest)
        data=json.loads(raw);self.assertEqual(visible_items(data)[-1]['headline'],'Смотреть')
        self.assertIn('/pick-',visible_items(data)[-1]['action'])

    def follow(self,action):
        self.assertTrue(action.startswith('content:'))
        u=urlsplit(action[8:]);path=u.path+('?' + u.query if u.query else '')
        return json.loads(self.get(path)[1])
    def test_home_to_quality_to_playlist_contract(self):
        from test_hls import ROOT,MEDIA
        import player
        m=MOVIES[0]
        with patch.object(cinema,'home_movies',return_value=([m],'')),              patch.object(cinema,'details',return_value={'poster':m.poster,'description':'Тест','genre':'Драма','year':m.year,'info':m.info}),              patch.object(player,'extract',return_value=('streams',player.choices(ROOT,MEDIA),{})):
            start=json.loads(self.get('/msx/start.json')[1])
            home=self.follow(start['parameter'])
            card=next(x for x in visible_items(home) if x.get('type')=='separate')
            detail=self.follow(card['action'])
            self.assertIn('pages',detail);self.assertNotIn('items',detail)
            cta=next(x for x in visible_items(detail) if x.get('headline')=='Смотреть')
            quality=self.follow(cta['action']);self.assertEqual(quality['hint'],'Выберите качество')
            play=self.follow(visible_items(quality)[0]['action'])
            action=visible_items(play)[0]['action'];self.assertTrue(action.startswith('video:'))
            h,body=self.get(urlsplit(action[6:]).path)
            self.assertEqual(h.get_content_type(),'application/vnd.apple.mpegurl')
            self.assertTrue(body.startswith(b'#EXTM3U'))
    def test_input_plugin_exact_contract(self):
        from urllib.parse import quote
        m=MOVIES[0]
        for language in ('ru','en'):
            action=app.search_action(language)
            self.assertEqual(action,'content:request:interaction:'+app.protected_url('search.json')+'?input={INPUT}|default|'+language+'|Фильмы и сериалы@https://msx.benzac.de/interaction/input.html')
            u=urlsplit(action.split('interaction:',1)[1].split('|',1)[0].replace('{INPUT}',quote('Синтел')))
            with patch.object(catalog,'search',return_value=([m],'')) as search:
                data=json.loads(self.get(u.path+'?'+u.query)[1])
            search.assert_called_once_with('Синтел')
            self.assertIn('template',data);self.assertIsInstance(data['items'],list)
            self.assertNotIn('pages',data);self.assertNotIn('layout',data['items'][0])
            self.assertTrue(data['items'][0]['action'].startswith('content:'))

if __name__=='__main__':unittest.main()
END_test_cinema_py
sha256sum "$d/player.py" "$d/catalog.py" "$d/vps_probe.py" > "$stage/core.sha"
cp "$d/player.py" "$d/catalog.py" "$d/vps_probe.py" "$stage/"
echo "=== CINEMA + HLS LOCAL TESTS ==="
(cd "$stage" && "$py" -m unittest -q test_hls test_ready test_dom test_cinema)
backup=$(mktemp -d /opt/doruwa-msx/cinema-fix-backup.XXXXXXXX)
cp -a "$d/msx_app.py" "$d/check.py" "$backup/"
if [ -f "$d/cinema.py" ];then cp -a "$d/cinema.py" "$backup/";fi
rollback() {
    trap - ERR
    set +e
    cp -a "$backup/msx_app.py" "$backup/check.py" "$d/"
    if [ -f "$backup/cinema.py" ];then cp -a "$backup/cinema.py" "$d/";else rm -f "$d/cinema.py";fi
    if systemctl restart "$s" && curl -fs --retry 5 --retry-connrefused --retry-delay 1 --max-time 3 http://127.0.0.1:18081/healthz >/dev/null;then
        echo "UPDATE_FAILED: restored original files and service"
    else
        echo "UPDATE_FAILED: restore attempted, check service; backup=$backup"
    fi
    exit 1
}
trap rollback ERR
install -m 0644 "$stage/msx_app.py" "$stage/cinema.py" "$stage/check.py" "$d/"
sha256sum -c "$stage/core.sha" >/dev/null
systemctl restart "$s"
curl -fs --retry 5 --retry-connrefused --retry-delay 1 --max-time 3 http://127.0.0.1:18081/healthz >/dev/null
"$py" "$d/check.py"
curl -fsS --max-time 3 http://127.0.0.1:18081/ui/icon/catalog-active.svg | grep -q '<svg'
trap - ERR
echo "PLAYER_CATALOG_CORE_UNCHANGED=OK"
echo "MSX_2.0.7_CINEMA=OK"

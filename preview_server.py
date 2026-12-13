"""TV UI preview with public metadata and explicitly configured HLS playback."""
import json
import os
import re
import time
import threading
import secrets
from collections import OrderedDict
from urllib.parse import urljoin, urlsplit, urlencode
import requests
from bs4 import BeautifulSoup
from pathlib import Path
from flask import Flask, jsonify, request, send_from_directory, abort, Response
from preview_hls import playback_action, automatic_playback_action

app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 8192
ROOT = Path(__file__).resolve().parent / "preview"
OLD = "https://raw.githubusercontent.com/doluev/search/tv-preview/preview/"
BASE = os.environ.get("RENDER_EXTERNAL_URL", "http://127.0.0.1:5000").rstrip("/")
VERSION = "2.3.4"
BUILD = "V10.4"

def read_json(name):
    return json.loads((ROOT / name).read_text(encoding="utf-8").replace(OLD, BASE + "/preview/"))

@app.after_request
def headers(response):
    response.headers["Access-Control-Allow-Origin"] = "*"
    response.headers["Access-Control-Allow-Methods"] = "GET, POST, OPTIONS"
    response.headers["Access-Control-Allow-Headers"] = "Content-Type"
    response.headers["X-Content-Type-Options"] = "nosniff"
    if response.mimetype == "application/json":
        response.headers["Cache-Control"] = "no-store"
    return response

@app.get("/health")
def health():
    return jsonify(status="ok", mode="tv-preview", catalog="kinovod-primary", ui="fixed-ten-posters", playback="configured-public-hls", version=VERSION, build=BUILD)

@app.get("/")
@app.get("/msx/start.json")
def start():
    return jsonify(name="Media Center "+BUILD, version=VERSION, parameter="content:" + BASE + "/preview/home.json?v="+VERSION)

@app.get("/preview/<name>")
def preview(name):
    if not re.fullmatch(r"[a-z0-9-]+\.(?:json|svg)", name) or not (ROOT / name).is_file():
        abort(404)
    if name.endswith(".svg"):
        return send_from_directory(ROOT, name, mimetype="image/svg+xml")
    data = read_json(name)
    if name == "library.json":
        return render_results("Демонстрационный каталог", demo_rows(), {"demo":"1"})
    if name == "settings.json":
        data["headline"]="Настройки • "+BUILD+" / "+VERSION
        data["pages"][0]["items"].extend([{"type":"button","layout":f"0,{n+3},6,1","title":label,"action":"content:"+BASE+"/preview/home.json?hero="+mode} for n,(mode,label) in enumerate([("continue","Демо: незавершённый"),("watchlist","Демо: хочу посмотреть"),("new","Демо: новинка")])])
    if name == "home.json":
        data["headline"]="Media Center • "+BUILD
        for i, lang in enumerate(("ru", "en")):
            data["pages"][0]["items"][i]["action"] = ("content:request:interaction:" + BASE + "/input?input={INPUT}|default|" + lang + "|Поиск фильма||||Введите название@https://msx.benzac.de/interaction/input.html")
        items=data["pages"][0]["items"]
        top=items[3]
        top.update(label="Каталог",image=BASE+"/preview/icon-catalog.svg",action="content:"+BASE+"/catalog.json")
        for item in items:
            for update in item.get("selection",{}).get("data",{}).get("actions",[]):
                if update.get("action")=="update:content:"+top["id"]:
                    d=update["data"]
                    d["label"]=d["label"].replace("Продолжить","Каталог")
                    d["image"]=d["image"].replace("icon-play-circle","icon-catalog")
        items[2]["action"]="content:"+BASE+"/catalog.json?section_name=new"
        hero=request.args.get("hero","new")
        n,label={"continue":(0,"ПРОДОЛЖИТЬ ПРОСМОТР"),"watchlist":(1,"ХОЧУ ПОСМОТРЕТЬ"),"new":(2,"НОВИНКА")}.get(hero,(2,"НОВИНКА"))
        film=read_json("library.json")["items"][n]
        items[4].update(titleHeader=label,headline=film["title"],image=film["image"],action=film["action"],text="Демонстрация приоритета баннера")
        data["background"]=BASE+"/preview/art-"+str(n)+"-wide.svg"
        if "hero" not in request.args:
            try:
                rows=home_rows()
                if not rows: raise ValueError("Catalog not cached yet")
                first=rows[0]
                items[4].update(titleHeader="НОВИНКА",headline=first["title"],image=first["image"],action=first["action"],text=first.get("titleFooter",""))
                for target, row in zip(items[5:8],rows[1:4]):
                    target.update(title=row["title"],image=row["image"],action=row["action"])
                if len(rows)<4:
                    del items[4+len(rows):8]
            except (requests.RequestException,ValueError):
                items[4].update(titleHeader="КИНОВОД",headline="Открыть каталог",image=BASE+"/preview/icon-catalog.svg",text="Загрузка данных источника",action="content:"+BASE+"/catalog.json")
                del items[5:8]
    return jsonify(data)

@app.get("/catalog.json")
def browse_catalog():
    return live_catalog(request.args.get("section_name",""))

@app.route("/input", methods=["GET", "POST"])
def search():
    q = (request.values.get("input") or "").strip()[:200]
    if request.args.get("demo")!="1":
        return live_search(q) if q else live_catalog(request.args.get("section_name",""))
    rows=demo_rows()
    if q:
        rows=[i for i in rows if q.casefold().replace("ё","е") in i["title"].casefold().replace("ё","е")]
    return render_results(q or ("Каталог • демо" if request.args.get("catalog")=="1" else "Демонстрационный каталог"),rows,{"input":q,"demo":"1","catalog":request.args.get("catalog","0")})

# Public metadata only; no player page scripts, stream URLs, cookies, or browser.
SOURCE="https://www.kinovod.xyz"
_CACHE=OrderedDict()
_QUERIES=OrderedDict()
_LOCK=threading.Lock()
_SLOTS=threading.BoundedSemaphore(2)
_HOME_REFRESH_AT=None
_HOME_REFRESHING=False

def home_rows():
    # Never block the MSX boot screen on a remote HTTP request.
    global _HOME_REFRESH_AT, _HOME_REFRESHING
    now=time.monotonic()
    with _LOCK:
        hit=_QUERIES.get(("catalog",""))
        rows=hit[1] if hit and now-hit[0]<1800 else []
        if (not hit or now-hit[0]>=300) and not _HOME_REFRESHING and (_HOME_REFRESH_AT is None or now-_HOME_REFRESH_AT>=60):
            _HOME_REFRESH_AT=now
            _HOME_REFRESHING=True
            threading.Thread(target=refresh_home_catalog,daemon=True).start()
    return rows

def refresh_home_catalog():
    global _HOME_REFRESHING
    try:
        source_rows("")
    except Exception:
        app.logger.warning("Home catalog refresh failed",exc_info=True)
    finally:
        with _LOCK:
            _HOME_REFRESHING=False

def text_value(node, limit=200):
    return node.get_text(" ",strip=True)[:limit] if node else ""

def safe_text(value):
    return str(value).replace("{","(").replace("}",")")

_POSTER_PATH=re.compile(r"/storage/(?:[0-9]{2,4}x[0-9]{2,4}/)?posters/[0-9]{4}/[0-9]{2}/[A-Za-z0-9_-]+\.(?:jpg|jpeg|png|webp)",re.I)
_POSTER_CACHE=OrderedDict()
_POSTER_SLOTS=threading.BoundedSemaphore(3)

def image_url(node,base):
    if node:
        for attr in ("data-src","data-original","src"):
            raw=node.get(attr)
            if not raw: continue
            url=urlsplit(urljoin(base,raw))
            if url.scheme=="https" and url.netloc==urlsplit(SOURCE).netloc and _POSTER_PATH.fullmatch(url.path):
                return BASE+"/poster"+url.path
    return BASE+"/preview/art-0.svg"

@app.get("/poster/<path:poster_path>")
def poster_asset(poster_path):
    path="/"+poster_path
    if not _POSTER_PATH.fullmatch(path): abort(404)
    now=time.monotonic()
    with _LOCK:
        hit=_POSTER_CACHE.get(path)
        if hit and now-hit[0]<86400:
            _POSTER_CACHE.move_to_end(path)
            return Response(hit[2],mimetype=hit[1],headers={"Cache-Control":"public, max-age=86400"})
    if not _POSTER_SLOTS.acquire(timeout=2): abort(503)
    try:
        with requests.get(SOURCE+path,headers={"User-Agent":"Mozilla/5.0","Accept":"image/jpeg,image/png,image/webp"},timeout=(3,5),allow_redirects=False,stream=True) as resp:
            kind=resp.headers.get("Content-Type","").split(";")[0].lower()
            if resp.status_code!=200 or kind not in ("image/jpeg","image/png","image/webp"): abort(502)
            raw=bytearray()
            for chunk in resp.iter_content(32768):
                raw.extend(chunk)
                if len(raw)>1024*1024: abort(502)
            body=bytes(raw)
            if not body: abort(502)
        if len(body)<=256*1024:
            with _LOCK:
                _POSTER_CACHE[path]=(now,kind,body)
                _POSTER_CACHE.move_to_end(path)
                while len(_POSTER_CACHE)>64: _POSTER_CACHE.popitem(last=False)
        return Response(body,mimetype=kind,headers={"Cache-Control":"public, max-age=86400"})
    except requests.RequestException:
        app.logger.warning("Poster fetch failed: %s",path)
        abort(502)
    finally:
        _POSTER_SLOTS.release()

def fetch_html(url,params=None):
    if urlsplit(url).scheme!="https" or urlsplit(url).netloc!=urlsplit(SOURCE).netloc:
        raise ValueError("Unexpected source")
    if not _SLOTS.acquire(blocking=False):
        raise ValueError("Busy")
    try:
        with requests.get(url,params=params,headers={"User-Agent":"Mozilla/5.0"},timeout=(3,8),allow_redirects=False,stream=True) as resp:
            if resp.status_code!=200:
                raise ValueError("Source unavailable")
            raw=bytearray()
            for chunk in resp.iter_content(65536):
                raw.extend(chunk)
                if len(raw)>2*1024*1024:
                    raise ValueError("Response too large")
            return BeautifulSoup(bytes(raw),"html.parser")
    finally:
        _SLOTS.release()

def message(title,detail):
    return jsonify({"type":"pages","headline":title,"background":BASE+"/preview/art-0-wide.svg","pages":[{"items":[{"type":"default","layout":"0,0,9,3","headline":title,"text":detail,"action":"content:"+BASE+"/preview/home.json"}]}]})

def source_rows(q):
    key=("search",q.casefold()) if q else ("catalog","")
    now=time.monotonic()
    with _LOCK:
        hit=_QUERIES.get(key)
        if hit and now-hit[0]<300:
            return hit[1]
    try:
        soup=fetch_html(SOURCE+"/search",{"query":q}) if q else fetch_html(SOURCE+"/")
        rows=[]
        seen=set()
        for item in soup.select("ul.items li.item, li.item",limit=120):
            a=item.select_one(".title a")
            if not a or not a.get("href"):
                continue
            link=urljoin(SOURCE,a["href"])
            if urlsplit(link).netloc!=urlsplit(SOURCE).netloc or urlsplit(link).scheme!="https":
                continue
            title=text_value(a)
            if not title or link in seen:
                continue
            seen.add(link)
            year=text_value(item.select_one(".year"))
            rating=text_value(item.select_one(".rating"))
            quality=text_value(item.select_one(".quality, .q"))
            country=text_value(item.select_one(".country, [itemprop=countryOfOrigin]"))
            poster=image_url(item.select_one(".poster img"),SOURCE)
            ident=secrets.token_urlsafe(12)
            with _LOCK:
                _CACHE[ident]=(now,link,title,year,rating,poster)
                while len(_CACHE)>600:
                    _CACHE.popitem(last=False)
            rows.append({"_year":year,"_rating":rating,"_country":country,"title":safe_text(title),"titleFooter":safe_text(", ".join(x for x in (year,quality,rating) if x)),"image":poster,"selection":{"headline":safe_text(title)},"action":"content:"+BASE+"/catalog/"+ident+".json"})
        if q:
            rows.sort(key=lambda i: (i["title"].casefold()==q.casefold(),i["title"].casefold().startswith(q.casefold())),reverse=True)
        elif not rows:
            raise ValueError("No catalog entries found")
        with _LOCK:
            _QUERIES[key]=(now,rows)
            while len(_QUERIES)>80:
                _QUERIES.popitem(last=False)
        return rows
    except Exception:
        app.logger.warning("Source metadata fetch failed",exc_info=True)
        if hit and now-hit[0]<1800:
            return hit[1]
        raise

def live_search(q):
    try:
        return render_results(q,source_rows(q),{"input":q})
    except Exception:
        return message("Поиск временно недоступен","Повторите поиск позже.")

def live_catalog(section_name=""):
    section_name="new" if section_name=="new" else ""
    try:
        return render_results("Новинки • Киновод" if section_name else "Каталог • Киновод",source_rows(""),{"catalog":"1","section_name":section_name})
    except Exception:
        return message("Каталог Киновода недоступен","Повторите попытку позже. Демонстрационные данные не подменяют каталог.")

@app.get("/catalog/<ident>.json")
def live_detail(ident):
    with _LOCK:
        entry=_CACHE.get(ident)
    if not entry or time.monotonic()-entry[0]>3600:
        return message("Карточка устарела","Выполните поиск заново.")
    _,link,title,year,rating,poster=entry
    catalog_title,catalog_year=title,year
    try:
        soup=fetch_html(link)
        title=text_value(soup.select_one("h1")) or title
        detail_poster=image_url(soup.select_one(".poster img, img[itemprop=image]"),link)
        if "/poster/" in detail_poster: poster=detail_poster
        description=text_value(soup.select_one('div.body[itemprop="description"]'),1500) or "Описание отсутствует"
        genres=[]
        for info in soup.select("div.info_item",limit=50):
            k=text_value(info.select_one(".key")).lower()
            val=info.select_one(".value")
            if k=="год":
                year=text_value(val) or year
            elif k=="жанр" and val:
                genres=[text_value(g) for g in val.select('[itemprop="genre"]',limit=10)]
        data=read_json("film-0.json")
        data["headline"]=safe_text(title)
        items=data["pages"][0]["items"]
        items[0]["image"]=poster
        action=(playback_action(catalog_title,catalog_year) or playback_action(title,year)
                or automatic_playback_action(soup,link))
        unavailable="info:Для этого фильма HLS-поток не настроен"
        items[0]["action"]=action or unavailable
        items[3]["headline"]=safe_text(" • ".join(genres+[year]) or "Фильм")
        items[3]["title"]="{col:#42E4D2}Рейтинг: "+safe_text(rating or "нет данных")+"{col}"
        items[4]["text"]="{txt:msx-white:"+safe_text(description)+"}"
        items[-1]["headline"]="Смотреть" if action else "HLS не настроен"
        items[-1]["action"]=action or unavailable
        return jsonify(data)
    except Exception:
        app.logger.warning("Detail fetch failed",exc_info=True)
        return message("Карточка недоступна","Попробуйте открыть её повторно.")

def demo_rows():
    data=read_json("library.json")["items"]
    years=[2026,2024,2021,2018,2013,2005]
    ratings=[8.5,7.2,9.0,6.8,8.1,7.7]
    countries=["Россия","США","Франция","Россия","Япония","Великобритания"]
    rows=[]
    for n,item in enumerate(data):
        for j in range(2):
            row=dict(item)
            row.update(_year=str(years[n]-j*3),_rating=str(ratings[n]-j*.3),_country=countries[(n+j)%6])
            if j:
                row["title"] += " — часть 2"
                row["selection"]={"headline":row["title"],"background":BASE+"/preview/art-"+str(n)+"-wide.svg"}
            row["titleFooter"]=f'{row["_year"]} • {float(row["_rating"]):.1f}'
            rows.append(row)
    return rows

def number(value):
    m=re.search(r"\d+(?:[.,]\d+)?",str(value))
    return float(m.group().replace(",",".")) if m else 0

def year_number(value):
    m=re.search(r"(?:19|20)\d{2}",str(value))
    return int(m.group()) if m else 0

def render_results(q, rows, base):
    year=request.args.get("year","")[:12]
    rating=request.args.get("rating","")[:8]
    country=request.args.get("country","")[:80]
    sort=request.args.get("sort","relevance")
    if sort not in ("relevance","year","rating"): sort="relevance"
    state=dict(base,year=year,rating=rating,country=country,sort=sort)
    def action(**change):
        return "content:"+BASE+"/input?"+urlencode(dict(state,**change))
    def countries(row):
        return [x.strip() for x in re.split(r"[,;/]",row.get("_country","")) if x.strip()]
    options=sorted({x for row in rows for x in countries(row)},key=str.casefold)
    # Country may be missing in source search results. Never invent it.
    def year_ok(row):
        y=year_number(row.get("_year",""))
        if not year: return True
        if year=="old": return 0<y<2000
        if year in ("2000","2010","2020"): return int(year)<=y<int(year)+10
        return y==year_number(year)
    selected=[r for r in rows if year_ok(r) and (not rating or number(r.get("_rating",""))>=number(rating)) and (not country or country.casefold() in [x.casefold() for x in countries(r)])]
    if sort!="relevance":
        selected=sorted(selected,key=lambda r:year_number(r.get("_year","")) if sort=="year" else number(r.get("_rating","")),reverse=True)
    visible=[{k:v for k,v in r.items() if not k.startswith("_")} for r in selected]
    # Explicit visible sidebar on every page, no remote Menu dependency.
    def button(title,**change):
        return {"title":title,"action":action(**change)}
    opts=[button("Сбросить фильтры",year="",rating="",country="",sort="relevance"),
          button("По релевантности",sort="relevance"),button("По году ↓",sort="year"),button("По рейтингу ↓",sort="rating")]
    opts += [button("Год: "+label+(" ✓" if year==value else ""),year=value) for value,label in [("","любой"),("2020","2020–2029"),("2010","2010–2019"),("2000","2000–2009"),("old","до 2000")]]
    opts += [button("Рейтинг: "+label+(" ✓" if rating==value else ""),rating=value) for value,label in [("","любой"),("6","6+"),("7","7+"),("8","8+"),("9","9+")]]
    opts += [button("Страна: любая"+(" ✓" if not country else ""),country="")]
    opts += [button("Страна: "+safe_text(x)+(" ✓" if x==country else ""),country=x) for x in options[:30]]
    if not options:
        opts.append({"title":"Страны не указаны в результатах источника"})
    summary=" • ".join(x for x in [safe_text(q),str(len(selected)),year,("★ "+rating+"+") if rating else "",safe_text(country),BUILD] if x)
    section=request.args.get("section","all")
    if request.args.get("view")=="filters":
        groups={"year":"Год:","rating":"Рейтинг:","country":"Страна:"}
        shown=opts
        if section in groups:
            shown=[o for o in opts if o["title"].startswith(groups[section]) or o["title"].startswith("Страны не")]
        elif section=="sort":
            shown=[o for o in opts if o["title"].startswith("По ")]
        shown=[{"title":"← К результатам","action":action()}]+shown
        return jsonify({"type":"list","headline":"Фильтры • "+BUILD,"background":BASE+"/preview/art-0-wide.svg","template":{"type":"button","layout":"0,0,6,1","color":"msx-glass","round":2},"items":shown})
    per=10
    cols=5
    pages=[]
    for offset in range(0,max(1,len(visible)),per):
        # Five large portrait tiles per row; 16 x 8 MSX grid.
        tiles=[{"type":"button","layout":"0,0,1,1","title":"⚙","selection":{"headline":"Фильтры"},"action":action(view="filters",section="all"),"round":2}]
        for n,row in enumerate(visible[offset:offset+per]):
            tile=dict(row)
            layout=f"{1+(n%cols)*3},{(n//cols)*4},3,4"
            tile.update(type="separate",layout=layout,color="#202d3f",imageFiller="fit",imageOverlay=0,imagePreload=True,round=True)
            tiles.append(tile)
        if not visible:
            tiles.append({"type":"default","layout":"2,2,12,3","headline":"Нет совпадений","text":"Измените фильтры","action":action(year="",rating="",country="")})
        pages.append({"items":tiles})
    return jsonify({"type":"pages","compress":True,"headline":summary,"background":BASE+"/preview/art-0-wide.svg","pages":pages})

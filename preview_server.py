"""Isolated TV UI preview, no accounts or third-party catalog playback."""
import json
import os
import re
import time
import threading
import secrets
from collections import OrderedDict
from urllib.parse import urljoin, urlsplit
import requests
from bs4 import BeautifulSoup
from pathlib import Path
from flask import Flask, jsonify, request, send_from_directory, abort

app = Flask(__name__)
app.config["MAX_CONTENT_LENGTH"] = 8192
ROOT = Path(__file__).resolve().parent / "preview"
OLD = "https://raw.githubusercontent.com/doluev/search/tv-preview/preview/"
BASE = os.environ.get("RENDER_EXTERNAL_URL", "http://127.0.0.1:5000").rstrip("/")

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
    return jsonify(status="ok", mode="tv-preview", catalog="live-metadata")

@app.get("/")
@app.get("/msx/start.json")
def start():
    return jsonify(name="Media Center Demo", version="2.1.0", parameter="content:" + BASE + "/preview/home.json")

@app.get("/preview/<name>")
def preview(name):
    if not re.fullmatch(r"[a-z0-9-]+\.(?:json|svg)", name) or not (ROOT / name).is_file():
        abort(404)
    if name.endswith(".svg"):
        return send_from_directory(ROOT, name, mimetype="image/svg+xml")
    data = read_json(name)
    if name == "home.json":
        for i, lang in enumerate(("ru", "en")):
            data["pages"][0]["items"][i]["action"] = ("content:request:interaction:" + BASE + "/input?input={INPUT}|default|" + lang + "|Поиск фильма||||Введите название@https://msx.benzac.de/interaction/input.html")
    return jsonify(data)

@app.route("/input", methods=["GET", "POST"])
def search():
    q = (request.values.get("input") or "").strip()[:200]
    if request.args.get("demo")!="1" and q:
        return live_search(q)
    data = read_json("library.json")
    data["headline"] = ("Поиск: " + q) if q else "Демонстрационный каталог"
    if q:
        matches = [i for i in data["items"] if q.casefold().replace("ё","е") in i["title"].casefold().replace("ё","е")]
        data["items"] = matches or [{"title":"Нет совпадений в демо","titleFooter":"Попробуйте Орбита или Маяк","action":"content:"+BASE+"/preview/library.json"}]
    return jsonify(data)

# Public metadata only; no player page scripts, stream URLs, cookies, or browser.
SOURCE="https://www.kinovod.xyz"
SAMPLE="video:https://msx.benzac.de/media/video1.mp4"
_CACHE=OrderedDict()
_QUERIES=OrderedDict()
_LOCK=threading.Lock()
_SLOTS=threading.BoundedSemaphore(2)

def text_value(node, limit=200):
    return node.get_text(" ",strip=True)[:limit] if node else ""

def safe_text(value):
    return str(value).replace("{","(").replace("}",")")

def image_url(node,base):
    value=urljoin(base,node.get("src","")) if node else ""
    return value if urlsplit(value).scheme=="https" and urlsplit(value).netloc else BASE+"/preview/art-0.svg"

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
            return BeautifulSoup(raw,"html.parser")
    finally:
        _SLOTS.release()

def message(title,detail):
    return jsonify({"type":"pages","headline":title,"background":BASE+"/preview/art-0-wide.svg","items":[{"type":"default","layout":"0,0,9,3","headline":title,"text":detail,"action":"content:"+BASE+"/preview/home.json"}]})

def live_search(q):
    key=q.casefold()
    now=time.monotonic()
    with _LOCK:
        hit=_QUERIES.get(key)
        if hit and now-hit[0]<300:
            return jsonify(hit[1])
    try:
        soup=fetch_html(SOURCE+"/search",{"query":q})
        rows=[]
        for item in soup.select("ul.items.with_spacer li.item",limit=40):
            a=item.select_one(".title a")
            if not a or not a.get("href"):
                continue
            link=urljoin(SOURCE,a["href"])
            if urlsplit(link).netloc!=urlsplit(SOURCE).netloc or urlsplit(link).scheme!="https":
                continue
            title=text_value(a)
            if not title:
                continue
            year=text_value(item.select_one(".year"))
            rating=text_value(item.select_one(".rating"))
            quality=text_value(item.select_one(".quality, .q"))
            poster=image_url(item.select_one(".poster img"),SOURCE)
            ident=secrets.token_urlsafe(12)
            with _LOCK:
                _CACHE[ident]=(now,link,title,year,rating,poster)
                while len(_CACHE)>600:
                    _CACHE.popitem(last=False)
            rows.append({"title":safe_text(title),"titleFooter":safe_text(", ".join(x for x in (year,quality,rating) if x)),"image":poster,"selection":{"headline":safe_text(title)},"action":"content:"+BASE+"/catalog/"+ident+".json"})
        rows.sort(key=lambda i: (i["title"].casefold()==key,i["title"].casefold().startswith(key)),reverse=True)
        data={"type":"pages","headline":safe_text(q)+" • "+str(len(rows)),"background":BASE+"/preview/art-0-wide.svg","template":{"type":"separate","layout":"0,0,3,6","color":"#202d3f","imageFiller":"fit","imageOverlay":0,"round":True},"items":rows or [{"title":"Ничего не найдено","action":"content:"+BASE+"/preview/home.json"}]}
        with _LOCK:
            _QUERIES[key]=(now,data)
            while len(_QUERIES)>80:
                _QUERIES.popitem(last=False)
        return jsonify(data)
    except (requests.RequestException,ValueError):
        return message("Каталог временно недоступен","Повторите поиск позже. Демонстрационные ролики доступны в Настройках.")

@app.get("/catalog/<ident>.json")
def live_detail(ident):
    with _LOCK:
        entry=_CACHE.get(ident)
    if not entry or time.monotonic()-entry[0]>3600:
        return message("Карточка устарела","Выполните поиск заново.")
    _,link,title,year,rating,poster=entry
    try:
        soup=fetch_html(link)
        title=text_value(soup.select_one("h1")) or title
        poster=image_url(soup.select_one(".poster img"),link)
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
        items[0]["action"]=SAMPLE
        items[3]["headline"]=safe_text(" • ".join(genres+[year]) or "Фильм")
        items[3]["title"]="{col:#42E4D2}Рейтинг: "+safe_text(rating or "нет данных")+"{col}"
        items[4]["text"]="{txt:msx-white:"+safe_text(description)+"}"
        items[-1]["headline"]="Тест видео"
        items[-1]["action"]=SAMPLE
        return jsonify(data)
    except (requests.RequestException,ValueError):
        return message("Карточка недоступна","Попробуйте открыть её повторно.")

from recommendations import recent_titles, find_backdrop, discover_titles, normalized
from flask import Flask, request, jsonify, g, has_request_context, send_from_directory, Response
from series_metadata import parse_series, tvmaze_metadata
from concurrent.futures import ThreadPoolExecutor
from collections import deque
import hashlib
import ipaddress
import socket
import secrets
import uuid
import click
import logging
import requests
from bs4 import BeautifulSoup
from datetime import datetime
from urllib.parse import urljoin, urlsplit, urlencode
from contextlib import contextmanager, closing
import sqlite3
import json
import hmac
import threading
import time
from playwright.sync_api import sync_playwright, TimeoutError as PlaywrightTimeout
import re
import os

app = Flask(__name__)
app.config['MAX_CONTENT_LENGTH'] = 16 * 1024

# Логирование
logging.basicConfig(level=logging.INFO, format="%(asctime)s - %(levelname)s - %(message)s")
logger = logging.getLogger(__name__)

# One Gunicorn worker; threads share bounded browser slots.
DB_PATH = os.environ.get("CACHE_DB", "cache.sqlite3")
SEARCH_TTL = 3600
RESULT_TTL = 300
JOB_TTL = 180
MAX_RESULTS = 100
MAX_BROWSER_JOBS = max(1, int(os.environ.get("MAX_BROWSER_JOBS", "1")))
MAX_PENDING_JOBS = max(0, int(os.environ.get("MAX_PENDING_JOBS", "4")))
MAX_USER_JOBS = max(1, int(os.environ.get("MAX_USER_JOBS", "2")))
USER_REQUEST_LIMIT = max(1, int(os.environ.get("USER_REQUEST_LIMIT", "60")))
executor = ThreadPoolExecutor(max_workers=MAX_BROWSER_JOBS, thread_name_prefix="browser")
active_jobs = {}
rate_lock = threading.Lock()
request_windows = {}
job_lock = threading.Lock()
schema_lock = threading.Lock()
schema_ready = set()
cleanup_lock = threading.Lock()
last_cleanup = {}
metrics_lock = threading.Lock()
started_at = time.monotonic()
metrics = {"requests": 0, "http_2xx": 0, "http_3xx": 0, "http_4xx": 0, "http_5xx": 0}
APP_VERSION = "2.2.2"
UI_BUILD = "V9"
API_TOKEN = os.environ.get("MSX_API_TOKEN", "")
BASE_URL = os.environ.get("BASE_URL") or os.environ.get("RENDER_EXTERNAL_URL") or "http://127.0.0.1:5000"
if not BASE_URL.startswith(("http://", "https://")):
    BASE_URL = "https://" + BASE_URL
BASE_URL = BASE_URL.rstrip("/")

@contextmanager
def database():
    path = os.path.abspath(DB_PATH)
    with closing(sqlite3.connect(DB_PATH, timeout=5)) as db:
        with db:
            if path not in schema_ready:
                with schema_lock:
                    if path not in schema_ready:
                        db.execute("PRAGMA journal_mode=WAL")
                        db.execute("BEGIN IMMEDIATE")
                        db.execute("CREATE TABLE IF NOT EXISTS movies (id INTEGER PRIMARY KEY AUTOINCREMENT, url TEXT NOT NULL, expires REAL NOT NULL, status TEXT, data TEXT, updated REAL, search_rating TEXT, owner_id TEXT NOT NULL DEFAULT 'legacy', session_id TEXT, detail_data TEXT)")
                        columns = {row[1] for row in db.execute("PRAGMA table_info(movies)")}
                        for name, declaration in (
                            ("search_rating", "TEXT"),
                            ("owner_id", "TEXT NOT NULL DEFAULT 'legacy'"),
                            ("session_id", "TEXT"),
                            ("detail_data", "TEXT"),
                        ):
                            if name not in columns:
                                db.execute("ALTER TABLE movies ADD COLUMN " + name + " " + declaration)
                        db.execute("CREATE TABLE IF NOT EXISTS users (id TEXT PRIMARY KEY, name TEXT UNIQUE NOT NULL, token_hash TEXT UNIQUE NOT NULL, enabled INTEGER NOT NULL DEFAULT 1)")
                        db.execute("CREATE TABLE IF NOT EXISTS favorites (id INTEGER PRIMARY KEY AUTOINCREMENT, owner_id TEXT NOT NULL, catalog_key TEXT NOT NULL, metadata TEXT NOT NULL, added REAL NOT NULL, UNIQUE(owner_id,catalog_key))")
                        db.execute("CREATE INDEX IF NOT EXISTS favorites_owner ON favorites(owner_id,added DESC)")
                        db.execute("CREATE TABLE IF NOT EXISTS watchlist (id INTEGER PRIMARY KEY AUTOINCREMENT, owner_id TEXT NOT NULL, catalog_key TEXT NOT NULL, metadata TEXT NOT NULL, added REAL NOT NULL, UNIQUE(owner_id,catalog_key))")
                        db.execute("CREATE INDEX IF NOT EXISTS watchlist_owner ON watchlist(owner_id,added DESC)")
                        db.execute("CREATE TABLE IF NOT EXISTS playback_tickets (id TEXT PRIMARY KEY, owner_id TEXT NOT NULL, catalog_key TEXT NOT NULL, metadata TEXT NOT NULL, created REAL NOT NULL, expires REAL NOT NULL, state INTEGER NOT NULL DEFAULT 0)")
                        db.execute("CREATE INDEX IF NOT EXISTS playback_expiry ON playback_tickets(expires)")
                        db.execute("CREATE TABLE IF NOT EXISTS watch_history (owner_id TEXT NOT NULL, catalog_key TEXT NOT NULL, metadata TEXT NOT NULL, playback_id TEXT NOT NULL, session_time REAL NOT NULL, updated REAL NOT NULL, state INTEGER NOT NULL, PRIMARY KEY(owner_id,catalog_key))")
                        db.execute("CREATE INDEX IF NOT EXISTS watch_history_owner ON watch_history(owner_id,updated DESC)")
                        db.execute("CREATE TABLE IF NOT EXISTS devices (id TEXT PRIMARY KEY, secret_hash TEXT UNIQUE NOT NULL, code TEXT UNIQUE, owner_id TEXT, created REAL NOT NULL, expires REAL NOT NULL, approved REAL)")
                        db.execute("CREATE INDEX IF NOT EXISTS devices_owner ON devices(owner_id)")
                        db.execute("CREATE INDEX IF NOT EXISTS devices_expiry ON devices(expires)")
                        db.execute("CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
                        db.execute("CREATE TABLE IF NOT EXISTS ui_preferences (owner_id TEXT PRIMARY KEY, theme TEXT NOT NULL)")
                        db.execute("CREATE INDEX IF NOT EXISTS movies_expiry ON movies(expires)")
                        db.commit()
                        schema_ready.add(path)
            yield db

def cleanup_expired(force=False):
    path = os.path.abspath(DB_PATH)
    with cleanup_lock:
        now = time.monotonic()
        if not force and now - last_cleanup.get(path, -60) < 60:
            return 0
        with database() as db:
            count = db.execute("DELETE FROM movies WHERE expires <= ?", (time.time(),)).rowcount
            db.execute("DELETE FROM playback_tickets WHERE expires <= ?", (time.time(),))
            db.execute("DELETE FROM devices WHERE expires <= ?", (time.time(),))
            db.execute("DELETE FROM watch_history WHERE updated <= ?", (time.time() - 180 * 86400,))
        last_cleanup[path] = now
        return count

def cache_movie(url, search_rating=None, owner_id="legacy", session_id=None):
    with database() as db:
        return db.execute("INSERT INTO movies (url, expires, search_rating, owner_id, session_id) VALUES (?, ?, ?, ?, ?)", (url, time.time() + SEARCH_TTL, search_rating, owner_id, session_id)).lastrowid

def cache_get(movie_id):
    with database() as db:
        row = db.execute("SELECT url, status, data, updated, search_rating, owner_id, session_id, detail_data FROM movies WHERE id=? AND expires>?", (movie_id, time.time())).fetchone()
    if not row:
        return None
    url, status, data, updated, search_rating, owner_id, session_id, detail_data = row
    if updated is not None and time.time() - updated > (JOB_TTL if status in ("queued", "parsing") else RESULT_TTL):
        status, data = None, None
    return {"url": url, "status": status, "data": json.loads(data) if data else None, "search_rating": search_rating, "owner_id": owner_id, "session_id": session_id, "detail_data": json.loads(detail_data) if detail_data else None}

def save_details(movie_id, details):
    with database() as db:
        db.execute("UPDATE movies SET detail_data=? WHERE id=? AND expires>?", (json.dumps(details, ensure_ascii=False), movie_id, time.time()))

# Original line-art icons, served locally with no user credentials or external dependency.
UI_ICONS = {
    "catalog": '<rect x="8" y="8" width="20" height="20" rx="3"/><rect x="36" y="8" width="20" height="20" rx="3"/><rect x="8" y="36" width="20" height="20" rx="3"/><rect x="36" y="36" width="20" height="20" rx="3"/>',
    "search": '<circle cx="27" cy="27" r="13"/><path d="M37 37l13 13"/>',
    "new-releases": '<path d="M32 7l5.6 16.4L54 29l-16.4 5.6L32 51l-5.6-16.4L10 29l16.4-5.6z"/><path d="M51 7v12m-6-6h12"/>',
    "play-circle": '<circle cx="32" cy="32" r="23"/><path d="M26 20l18 12-18 12z"/>',
    "bookmark": '<path d="M17 10h30v44L32 43 17 54z"/>',
    "star": '<path d="M32 7l8 17 19 3-14 13 3 19-16-9-16 9 3-19L5 27l19-3z"/>',
    "history": '<path d="M9 29a23 23 0 1 1 7 19M9 12v17h17M32 19v14l10 6"/>',
    "settings": '<circle cx="32" cy="32" r="8"/><path d="M27 8h10l2 8 7 4 8-2 5 9-6 6v7l6 6-5 9-8-2-7 4-2 7H27l-2-7-7-4-8 2-5-9 6-6v-7l-6-6 5-9 8 2 7-4z" transform="translate(4 -1) scale(.88)"/>',
    "tv": '<rect x="7" y="12" width="50" height="35" rx="5"/><path d="M24 55h16M32 47v8"/>',
    "build": '<path d="M37 8a13 13 0 0 0-14 17L9 39a8 8 0 0 0 11 11l14-14A13 13 0 0 0 51 22l-9 9-9-9z"/>',
    "language": '<circle cx="32" cy="32" r="23"/><ellipse cx="32" cy="32" rx="11" ry="23"/><path d="M9 32h46M14 20h36M14 44h36"/>',
}
def icon_url(name, active=False):
    return BASE_URL.rstrip("/") + "/ui/icon/" + name + ("-active" if active else "") + ".svg"

@app.route("/ui/icon/<name>.svg")
def ui_icon(name):
    active=name.endswith("-active")
    drawing=UI_ICONS.get(name.removesuffix("-active"))
    if drawing is None:
        return Response(status=404)
    return Response('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" fill="none" stroke="'+('#42E4D2' if active else '#E2F3F4')+'" stroke-width="3.5" stroke-linecap="round" stroke-linejoin="round">'+drawing+'</svg>',mimetype="image/svg+xml",headers={"Cache-Control":"public, max-age=86400"})

@app.route("/ui/backdrop.svg")
def ui_backdrop():
    if request.args.get("minimal")=="1":
        return Response('<svg xmlns="http://www.w3.org/2000/svg" width="1920" height="1080"><rect width="100%" height="100%" fill="#101820"/></svg>',mimetype="image/svg+xml",headers={"Cache-Control":"public, max-age=86400"})
    # A local, original atmospheric gradient; no extra remote image request.
    return Response('<svg xmlns="http://www.w3.org/2000/svg" width="1920" height="1080" viewBox="0 0 1920 1080"><defs><linearGradient id="base" x2="1" y2="1"><stop stop-color="#08111f"/><stop offset="1" stop-color="#101c2c"/></linearGradient><radialGradient id="glow"><stop stop-color="#184d55" stop-opacity=".85"/><stop offset="1" stop-color="#184d55" stop-opacity="0"/></radialGradient></defs><rect width="1920" height="1080" fill="url(#base)"/><ellipse cx="1450" cy="210" rx="840" ry="600" fill="url(#glow)"/></svg>',mimetype="image/svg+xml",headers={"Cache-Control":"public, max-age=86400"})

THEMES={"cinema":"Кинотеатр","signature":"Фирменный","minimal":"Минимализм"}

def ui_theme():
    if not hasattr(g,"ui_theme"):
        with database() as db:
            row=db.execute("SELECT theme FROM ui_preferences WHERE owner_id=?",(g.owner_id,)).fetchone()
        g.ui_theme=row[0] if row and row[0] in THEMES else "cinema"
    return g.ui_theme

def ui_backdrop_url():
    return BASE_URL.rstrip("/") + ("/ui/backdrop.svg?minimal=1" if ui_theme()=="minimal" else "/ui/backdrop.svg")

def film_background(title, year="", known=""):
    if ui_theme()!="cinema":
        return ui_backdrop_url()
    if isinstance(known,str) and re.fullmatch(r"https://image\.tmdb\.org/t/p/w1280/[A-Za-z0-9_.-]+",known):
        return known
    match=re.search(r"(?:19|20)\d{2}",str(year or ""))
    if not match or not os.getenv("TMDB_READ_TOKEN","").strip():
        return ui_backdrop_url()
    return "resolve:"+action_url("/ui/resolve-backdrop",title=title[:200],year=match.group())

def poster_selection(title,year="",known=""):
    return {"headline":title,"background":film_background(title,year,known)}

@app.route("/ui/resolve-backdrop",methods=["POST","GET"])
def resolve_backdrop():
    title=request.args.get("title","").strip()
    year=request.args.get("year","")
    url=ui_backdrop_url()
    if ui_theme()=="cinema" and 0<len(title)<=200 and re.fullmatch(r"(?:19|20)\d{2}",year):
        url=find_backdrop(title,year) or url
    return jsonify({"response":{"status":200,"text":"OK","data":{"url":url}}})

@app.route("/ui/theme",methods=["POST"])
def set_ui_theme():
    if not API_TOKEN:
        return jsonify({"error":"Unavailable"}),403
    theme=request.args.get("theme","")
    if theme not in THEMES:
        return jsonify({"error":"Invalid theme"}),400
    with database() as db:
        db.execute("INSERT INTO ui_preferences(owner_id,theme) VALUES (?,?) ON CONFLICT(owner_id) DO UPDATE SET theme=excluded.theme",(g.owner_id,theme))
    return msx_action("content:"+action_url("/home.json"))

@app.route("/ui/settings.json")
def ui_settings():
    if not API_TOKEN:
        return jsonify({"error":"Unavailable"}),403
    items=[{"title":label+(" ✓" if mode==ui_theme() else ""),"action":"execute:"+action_url("/ui/theme",theme=mode)} for mode,label in THEMES.items()]
    items.extend([{"title":"Включить скругления MSX","action":"settings:rounded_style:1"},{"title":"Выключить скругления MSX","action":"settings:rounded_style:0"},{"title":"Назад","action":"content:"+action_url("/preferences.json")}])
    return series_panel("Оформление",items)

def ui_control(layout,title,icon,action,color="#24354a"):
    return {"type":"control","layout":layout,"label":title,"color":color,
            "image":icon_url(icon),"imageFiller":"fit","round":2,"action":action}

def focus_style(items):
    # MSX selection actions are persistent: reset every other control on focus.
    controls = []
    for n,item in enumerate(items):
        if item.get("action"):
            item["id"] = "ui-" + str(n)
        if item.get("type") == "control" or item.get("type")=="default" and item.get("headline") and item.get("image","").startswith(BASE_URL.rstrip("/")+"/ui/icon/"):
            controls.append(item)
    for selected in items:
        if not selected.get("id"):
            continue
        updates=[]
        for item in controls:
            active = item is selected
            icon = item["image"].rsplit("/",1)[1].removesuffix(".svg")
            field="label" if item["type"]=="control" else "headline"
            label=item[field]
            updates.append({"action":"update:content:"+item["id"],"data":{
                field:("{col:#42E4D2}"+label+"{col}") if active else label,
                "image":icon_url(icon,active),
                "color":"#183F47" if active else item["color"]}})
        if updates:
            selected.setdefault("selection",{}).update({"action":"data","data":{"actions":updates}})
    return items

def detail_response(details, item_id):
    # The cache contains metadata only. The visual layout is built on a copy
    # after saving; stored snapshots remain unchanged.
    series = details.pop("_series", None)
    details.pop("_series_revision", None)
    card = details["pages"][0]["items"][0]
    description=card.get("text","")
    genre=card.get("titleHeader","")
    rating=card.get("title","")
    year=card.get("titleFooter","")
    action = "content:" + action_url(f"/series/{item_id}.json") if series is not None else "panel:" + action_url("/video.json", id=item_id)
    # Large portrait poster, independent description and a full-width primary CTA.
    card.update({"type":"default","layout":"0,0,4,6","imageFiller":"fit",
                 "imageOverlay":0,"color":"#101c2c","action":action,"text":"",
                 "headline":"","titleHeader":"","title":"","titleFooter":""})
    card.pop("imageWidth",None)
    items=[card]
    if API_TOKEN:
        items.extend([
            ui_control("8,4,4,1","В избранное","star","execute:" + action_url(f"/favorites/add/{item_id}")),
            ui_control("4,4,4,1","Хочу посмотреть","bookmark","execute:" + action_url(f"/watchlist/add/{item_id}"))
        ])
    # Space is a documented non-selectable item; description never steals focus.
    safe_description=description.replace("{","(").replace("}",")")
    summary={"type":"space","layout":"4,1,8,3","color":"#132438",
             "headline":"О сериале" if series is not None else "О фильме","text":"{txt:msx-white:"+safe_description+"}"}
    details["pages"][0]["headline"]=", ".join(part for part in details["pages"][0].get("headline","").split(", ") if part.casefold()!=details["headline"].casefold())
    meta={"type":"space","layout":"4,0,8,1","color":"#132438","headline":genre or "Жанр не указан",
          "title":"{col:#42E4D2}"+rating+"{col}","alignment":"title-right|text-left","centration":"title|text"}
    items.extend([summary,meta])
    play={"type":"default","layout":"4,5,8,1",
          "headline":"Сезоны и серии" if series is not None else "Смотреть",
          "image":icon_url("play-circle"),"imageWidth":1,"imageFiller":"fit",
          "centration":"text","alignment":"text-center","color":"#146c69","wrapperColor":"#146c69","focus":True,"action":action}
    items.append(play)
    details["pages"][0]["items"]=focus_style(items)
    details["background"]=film_background(details["headline"],year)
    details["transparent"]=False
    return jsonify(details)


def set_status(movie_id, status, data=None):
    with database() as db:
        db.execute("UPDATE movies SET status=?, data=?, updated=? WHERE id=?", (status, json.dumps(data) if data else None, time.time(), movie_id))

def token_hash(token):
    return hashlib.sha256(token.encode()).hexdigest()

def issue_user(name):
    name = name.strip()
    if not name or len(name) > 80:
        raise ValueError("Invalid user name")
    token = secrets.token_urlsafe(32)
    with database() as db:
        db.execute("INSERT INTO users (id,name,token_hash,enabled) VALUES (?,?,?,1) ON CONFLICT(name) DO UPDATE SET token_hash=excluded.token_hash, enabled=1", (uuid.uuid4().hex, name, token_hash(token)))
    return token

def revoke_user(name):
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("DELETE FROM devices WHERE owner_id IN (SELECT id FROM users WHERE name=?)",(name,))
        return bool(db.execute("UPDATE users SET enabled=0 WHERE name=?", (name,)).rowcount)

@app.cli.command("issue-user")
@click.argument("name")
def issue_user_command(name):
    click.echo(issue_user(name))

@app.cli.command("revoke-user")
@click.argument("name")
def revoke_user_command(name):
    if not revoke_user(name):
        raise click.ClickException("User not found")
    click.echo("Access revoked")

@app.cli.command("list-users")
def list_users_command():
    with database() as db:
        rows = db.execute("SELECT name, enabled FROM users ORDER BY name").fetchall()
    for name, enabled in rows:
        click.echo(name + (" [active]" if enabled else " [revoked]"))

def action_url(path, **params):
    token = getattr(g, "access_token", "") if has_request_context() else API_TOKEN
    if token:
        params["token"] = token
    return BASE_URL + path + ("?" + urlencode(params) if params else "")

def owned_movie(movie_id):
    entry = cache_get(movie_id)
    return entry if entry and entry["owner_id"] == g.owner_id else None

@app.before_request
def require_token():
    g.owner_id = "legacy"
    g.access_token = ""
    if request.endpoint in ("health_check","pair_plugin","device_begin","device_status","device_logout","ui_icon","ui_backdrop"):
        return
    if request.endpoint == "msx_start" and not request.args.get("token") and not request.headers.get("Authorization"):
        return
    token = request.args.get("token", "")
    if not token and request.headers.get("Authorization","").startswith("Bearer "):
        token = request.headers["Authorization"][7:]
    if len(token) > 256:
        return jsonify({"error": "Unauthorized"}), 401
    is_admin = bool(API_TOKEN and hmac.compare_digest(token.encode(), API_TOKEN.encode()))
    if API_TOKEN and not is_admin:
        with database() as db:
            user = db.execute("SELECT id FROM users WHERE token_hash=? AND enabled=1", (token_hash(token),)).fetchone() if token else None
            if token and not user:
                user = db.execute("SELECT u.id FROM devices d JOIN users u ON u.id=d.owner_id WHERE d.secret_hash=? AND d.approved IS NOT NULL AND d.expires>? AND u.enabled=1", (token_hash(token),time.time())).fetchone()
        if not user:
            return jsonify({"error": "Unauthorized"}), 401
        g.owner_id = user[0]
    elif not API_TOKEN and token:
        return jsonify({"error": "Unauthorized"}), 401
    g.access_token = token
    if request.endpoint == "diagnostic_status" and not is_admin:
        return jsonify({"error": "Forbidden"}), 403
    if g.owner_id != "legacy" and request.endpoint in ("input_handler", "search_film_details", "video_handler", "series_seasons", "series_episodes", "series_episode_detail", "favorites_list", "favorite_detail", "favorite_add", "favorite_remove", "history_list", "history_clear", "playback_event", "watchlist_list", "watchlist_detail", "watchlist_add", "watchlist_remove", "new_releases", "new_release_detail", "new_release_save", "resolve_backdrop", "set_ui_theme", "catalog_view"):
        now = time.monotonic()
        with rate_lock:
            for uid, window in list(request_windows.items()):
                if not window or window[-1] <= now - 60:
                    request_windows.pop(uid, None)
            window = request_windows.setdefault(g.owner_id, deque())
            while window and window[0] <= now - 60:
                window.popleft()
            if len(window) >= USER_REQUEST_LIMIT:
                return jsonify({"error": "Too many requests"}), 429, {"Retry-After": "60"}
            window.append(now)

def retry_panel(movie_id, message, retry=False):
    return jsonify({"type": "list", "headline": message,
                    "template": {"type": "button", "layout": "0,0,6,1", "color": "msx-glass"},
                    "items": [
        {"title": "Повторить", "action": "panel:" + action_url("/video.json", id=movie_id, **({"retry": 1} if retry else {}))}
    ]})

@app.route("/msx-test.json")
def msx_test():
    """Device diagnostics using published developer sample media."""
    return jsonify({
        "type": "pages",
        "headline": "MSX — проверка телевизора",
        "template": {"type": "button", "layout": "0,0,6,2", "color": "msx-glass"},
        "items": [
            {"title": "1. MP4", "titleFooter": "Демонстрационное видео MSX", "playerLabel": "MSX MP4 test", "action": "video:https://msx.benzac.de/media/video1.mp4"},
            {"title": "2. HLS", "titleFooter": "Apple Bip Bop", "playerLabel": "Apple HLS test", "action": "video:https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/bipbop_16x9_variant.m3u8"},
            {"title": "3. Панель", "titleFooter": "Проверка вложенного JSON", "action": "panel:" + action_url("/msx-test-panel.json")}
        ]
    })

@app.route("/msx-test-panel.json")
def msx_test_panel():
    return jsonify({"type": "pages", "headline": "Панель работает",
                    "pages": [{"items": [{"type": "default", "layout": "0,0,6,2",
                                           "headline": "JSON получен",
                                           "text": "Вернитесь назад с помощью пульта."}]}]})

def msx_action(action):
    return jsonify({"response":{"status":200,"text":"OK","data":{"action":action}}})

def library_enabled():
    return bool(API_TOKEN)

@app.route("/favorites/add/<int:item_id>", methods=["POST"])
def favorite_add(item_id):
    if not library_enabled():
        return jsonify({"error":"Configure authentication first"}),403
    entry = owned_movie(item_id)
    if not entry or not entry["detail_data"]:
        return jsonify({"error":"Карточка не найдена"}),404
    details = entry["detail_data"]
    card = details["pages"][0]["items"][0]
    snapshot = {"title":details["headline"],"subtitle":details["pages"][0].get("headline",""),"text":card.get("text",""),"rating":card.get("title",""),"year":card.get("titleFooter",""),"genres":card.get("titleHeader",""),"image":card.get("image","")}
    key = hashlib.sha256(entry["url"].encode()).hexdigest()
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        count = db.execute("SELECT COUNT(*) FROM favorites WHERE owner_id=?", (g.owner_id,)).fetchone()[0]
        exists = db.execute("SELECT id FROM favorites WHERE owner_id=? AND catalog_key=?", (g.owner_id,key)).fetchone()
        if count >= 500 and not exists:
            return msx_action("warn:Достигнут лимит избранного (500)")
        db.execute("INSERT INTO favorites(owner_id,catalog_key,metadata,added) VALUES (?,?,?,?) ON CONFLICT(owner_id,catalog_key) DO UPDATE SET metadata=excluded.metadata", (g.owner_id,key,json.dumps(snapshot,ensure_ascii=False),time.time()))
    return msx_action("success:Добавлено в избранное")

@app.route("/favorites.json")
def favorites_list():
    if not library_enabled():
        return jsonify({"error":"Configure authentication first"}),403
    with database() as db:
        rows = db.execute("SELECT id,metadata FROM favorites WHERE owner_id=? ORDER BY added DESC,id DESC", (g.owner_id,)).fetchall()
    items = []
    for fid, raw in rows:
        meta = json.loads(raw)
        items.append({"title":meta["title"],"titleFooter":meta["year"],"image":meta["image"],"selection":poster_selection(meta["title"],meta["year"],meta.get("backdrop","")),"action":"content:" + action_url(f"/favorites/{fid}.json")})
    return jsonify({"type":"pages","background":ui_backdrop_url(),"headline":"Моё избранное","template":{"type":"separate","layout":"0,0,3,6","color":"#202d3f","imageFiller":"fit","imageOverlay":0,"imagePreload":False,"round":True},"items":items or [{"title":"Избранное пока пусто"}]})

@app.route("/favorites/<int:favorite_id>.json")
def favorite_detail(favorite_id):
    if not library_enabled():
        return jsonify({"error":"Configure authentication first"}),403
    with database() as db:
        row = db.execute("SELECT metadata FROM favorites WHERE id=? AND owner_id=?", (favorite_id,g.owner_id)).fetchone()
    if not row:
        return jsonify({"error":"Не найдено"}),404
    m = json.loads(row[0])
    return jsonify({"type":"pages","headline":m["title"],"background":film_background(m["title"],m["year"],m.get("backdrop","")),"pages":[{"headline":m["subtitle"],"items":[
        {"type":"default","layout":"0,0,8,6","headline":m["title"],"text":m["text"],"title":m["rating"],"titleHeader":m["genres"],"titleFooter":m["year"],"image":m["image"],"imageWidth":4},
        {"type":"button","layout":"8,0,4,1","title":"Удалить из избранного","action":"execute:" + action_url(f"/favorites/remove/{favorite_id}")},
        {"type":"button","layout":"8,1,4,1","title":"Найти в каталоге","action":"content:" + action_url("/input",input=m["title"])}
    ]}]})

@app.route("/favorites/remove/<int:favorite_id>", methods=["POST"])
def favorite_remove(favorite_id):
    if not library_enabled():
        return jsonify({"error":"Configure authentication first"}),403
    with database() as db:
        removed = db.execute("DELETE FROM favorites WHERE id=? AND owner_id=?", (favorite_id,g.owner_id)).rowcount
    if not removed:
        return jsonify({"error":"Не найдено"}),404
    return msx_action("content:" + action_url("/favorites.json"))

@app.route("/watchlist/add/<int:item_id>", methods=["POST"])
def watchlist_add(item_id):
    if not library_enabled():
        return jsonify({"error":"Configure authentication first"}),403
    entry = owned_movie(item_id)
    if not entry or not entry["detail_data"]:
        return jsonify({"error":"Карточка не найдена"}),404
    details = entry["detail_data"]
    card = details["pages"][0]["items"][0]
    snapshot = {"title":details["headline"],"subtitle":details["pages"][0].get("headline",""),"text":card.get("text",""),"rating":card.get("title",""),"year":card.get("titleFooter",""),"genres":card.get("titleHeader",""),"image":card.get("image","")}
    key = hashlib.sha256(entry["url"].encode()).hexdigest()
    return save_watchlist(key, snapshot)


def save_watchlist(key, snapshot):
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        count = db.execute("SELECT COUNT(*) FROM watchlist WHERE owner_id=?", (g.owner_id,)).fetchone()[0]
        exists = db.execute("SELECT id FROM watchlist WHERE owner_id=? AND catalog_key=?", (g.owner_id,key)).fetchone()
        if count >= 500 and not exists:
            return msx_action("warn:Достигнут лимит списка (500)")
        db.execute("INSERT INTO watchlist(owner_id,catalog_key,metadata,added) VALUES (?,?,?,?) ON CONFLICT(owner_id,catalog_key) DO UPDATE SET metadata=excluded.metadata", (g.owner_id,key,json.dumps(snapshot,ensure_ascii=False),time.time()))
    return msx_action("success:Добавлено в «Хочу посмотреть»")

@app.route("/watchlist.json")
def watchlist_list():
    if not library_enabled():
        return jsonify({"error":"Configure authentication first"}),403
    with database() as db:
        rows = db.execute("SELECT id,metadata FROM watchlist WHERE owner_id=? ORDER BY added DESC,id DESC", (g.owner_id,)).fetchall()
    items = []
    for fid, raw in rows:
        meta = json.loads(raw)
        items.append({"title":meta["title"],"titleFooter":meta["year"],"image":meta["image"],"selection":poster_selection(meta["title"],meta["year"],meta.get("backdrop","")),"action":"content:" + action_url(f"/watchlist/{fid}.json")})
    return jsonify({"type":"pages","background":ui_backdrop_url(),"headline":"Хочу посмотреть","template":{"type":"separate","layout":"0,0,3,6","color":"#202d3f","imageFiller":"fit","imageOverlay":0,"imagePreload":False,"round":True},"items":items or [{"title":"Список пока пуст"}]})

@app.route("/watchlist/<int:watchlist_id>.json")
def watchlist_detail(watchlist_id):
    if not library_enabled():
        return jsonify({"error":"Configure authentication first"}),403
    with database() as db:
        row = db.execute("SELECT metadata FROM watchlist WHERE id=? AND owner_id=?", (watchlist_id,g.owner_id)).fetchone()
    if not row:
        return jsonify({"error":"Не найдено"}),404
    m = json.loads(row[0])
    return jsonify({"type":"pages","headline":m["title"],"background":film_background(m["title"],m["year"],m.get("backdrop","")),"pages":[{"headline":m["subtitle"],"items":[
        {"type":"default","layout":"0,0,8,6","headline":m["title"],"text":m["text"],"title":m["rating"],"titleHeader":m["genres"],"titleFooter":m["year"],"image":m["image"],"imageWidth":4},
        {"type":"button","layout":"8,0,4,1","title":"Убрать из списка","action":"execute:" + action_url(f"/watchlist/remove/{watchlist_id}")},
        {"type":"button","layout":"8,1,4,1","title":"Найти в каталоге","action":"content:" + action_url("/input",input=m["title"])}
    ]}]})

@app.route("/watchlist/remove/<int:watchlist_id>", methods=["POST"])
def watchlist_remove(watchlist_id):
    if not library_enabled():
        return jsonify({"error":"Configure authentication first"}),403
    with database() as db:
        removed = db.execute("DELETE FROM watchlist WHERE id=? AND owner_id=?", (watchlist_id,g.owner_id)).rowcount
    if not removed:
        return jsonify({"error":"Не найдено"}),404
    return msx_action("content:" + action_url("/watchlist.json"))

@app.route("/new.json")
def new_releases():
    kind = request.args.get("kind", "")
    if kind not in ("movie", "tv"):
        return series_panel("Рекомендации и новинки", [
            {"title":"Новые фильмы","action":"content:" + action_url("/new.json",kind="movie")},
            {"title":"Новые сериалы","action":"content:" + action_url("/new.json",kind="tv")},
            {"title":"Данные: TMDB — не гарантия наличия в каталоге"},
            {"title":"О TMDB","action":"content:" + action_url("/new/about.json")}
        ])
    if not os.getenv("TMDB_READ_TOKEN", "").strip():
        return series_panel("Новинки", [{"title":"Источник ещё не настроен: TMDB_READ_TOKEN"}])
    try:
        records = recent_titles(kind)
    except Exception as exc:
        logger.warning("Recommendations unavailable: %s", type(exc).__name__)
        return series_panel("Новинки", [{"title":"Источник временно недоступен"}])
    items = [{"title":m["title"],"image":m["image"],"titleFooter":m["year"],"selection":poster_selection(m["title"],m["year"],m.get("backdrop","")),"action":"content:" + action_url(f"/new/{kind}/{m['id']}.json")} for m in records]
    return jsonify({"type":"pages","background":ui_backdrop_url(),"headline":"Новые фильмы" if kind=="movie" else "Новые сериалы","template":{"type":"separate","layout":"0,0,3,6","color":"#202d3f","imageFiller":"fit","imageOverlay":0,"imagePreload":False,"round":True},"items":items or [{"title":"Нет новинок за выбранный период"}]})

def new_release_record(kind, ident):
    if kind not in ("movie","tv") or not os.getenv("TMDB_READ_TOKEN","").strip():
        return None
    try:
        return next((m for m in recent_titles(kind) if m["id"] == ident), None)
    except Exception as exc:
        logger.warning("Recommendations unavailable: %s",type(exc).__name__)
        return None

@app.route("/new/<kind>/<int:ident>.json")
def new_release_detail(kind,ident):
    m = new_release_record(kind,ident)
    if not m:
        return jsonify({"error":"Новинка не найдена; откройте список заново"}),404
    items = [
        {"type":"default","layout":"0,0,8,6","headline":m["title"],"text":m["text"],"title":m["rating"],"titleFooter":m["year"],"image":m["image"],"imageWidth":4},
        {"type":"button","layout":"8,0,4,1","title":"Найти в каталоге","action":"content:" + action_url("/input",input=m["title"])}
    ]
    if API_TOKEN:
        items.append({"type":"button","layout":"8,1,4,1","title":"Хочу посмотреть","action":"execute:" + action_url(f"/new/{kind}/{ident}/save")})
    return jsonify({"type":"pages","headline":m["title"],"background":film_background(m["title"],m["year"],m.get("backdrop","")),"pages":[{"headline":"TMDB • "+m["subtitle"],"items":items}]})

@app.route("/new/<kind>/<int:ident>/save",methods=["POST"])
def new_release_save(kind,ident):
    if not library_enabled():
        return jsonify({"error":"Configure authentication first"}),403
    m = new_release_record(kind,ident)
    if not m:
        return jsonify({"error":"Новинка не найдена"}),404
    return save_watchlist(f"tmdb:{kind}:{ident}",{k:v for k,v in m.items() if k != "id"})

@app.route("/new/about.json")
def new_about():
    return series_panel("О приложении",[
        {"title":"TMDB","titleFooter":"https://www.themoviedb.org/"},
        {"title":"This product uses the TMDB API but is not endorsed or certified by TMDB."}
    ])

def resume_key(owner, catalog_key):
    return "msx-" + hashlib.sha256((owner + ":" + catalog_key).encode()).hexdigest()[:40]

def playback_properties(entry):
    key = hashlib.sha256(entry["url"].encode()).hexdigest()
    props = {"resume:key": resume_key(g.owner_id, key)}
    # Persist only minimal metadata. No stream URLs or access tokens.
    details = entry.get("detail_data")
    if not API_TOKEN or not details:
        return props
    card = details["pages"][0]["items"][0]
    meta = {"title": details["headline"], "year": card.get("titleFooter",""), "image": card.get("image",""),"text":card.get("text","")}
    ticket = secrets.token_urlsafe(24)
    now = time.time()
    with database() as db:
        db.execute("INSERT INTO playback_tickets(id,owner_id,catalog_key,metadata,created,expires) VALUES (?,?,?,?,?,?)", (ticket,g.owner_id,key,json.dumps(meta,ensure_ascii=False),now,now+86400))
    for trigger in ("start","complete"):
        props["trigger:"+trigger] = "execute:service:silent:" + action_url("/history/event",ticket=ticket,event=trigger)
    props["trigger:98%"] = "shot:execute:service:silent:" + action_url("/history/event",ticket=ticket,event="complete")
    return props

@app.route("/history/event", methods=["POST"])
def playback_event():
    if not API_TOKEN:
        return jsonify({"error":"Configure authentication first"}),403
    ticket = request.args.get("ticket","")
    event = request.args.get("event","")
    if event not in ("start","complete") or len(ticket)>100:
        return jsonify({"error":"Invalid event"}),400
    state = 1 if event=="start" else 2
    now = time.time()
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute("SELECT catalog_key,metadata,created,state FROM playback_tickets WHERE id=? AND owner_id=? AND expires>?",(ticket,g.owner_id,now)).fetchone()
        if not row:
            return jsonify({"error":"Not found"}),404
        key,meta,created,old_state = row
        if state > old_state:
            db.execute("UPDATE playback_tickets SET state=? WHERE id=?",(state,ticket))
            db.execute("""INSERT INTO watch_history(owner_id,catalog_key,metadata,playback_id,session_time,updated,state) VALUES (?,?,?,?,?,?,?)
                ON CONFLICT(owner_id,catalog_key) DO UPDATE SET metadata=excluded.metadata,playback_id=excluded.playback_id,session_time=excluded.session_time,updated=excluded.updated,state=excluded.state
                WHERE excluded.session_time > watch_history.session_time OR (excluded.playback_id=watch_history.playback_id AND excluded.state>watch_history.state)""",(g.owner_id,key,meta,ticket,created,now,state))
            db.execute("DELETE FROM watch_history WHERE owner_id=? AND catalog_key IN (SELECT catalog_key FROM watch_history WHERE owner_id=? ORDER BY updated DESC,catalog_key LIMIT -1 OFFSET 200)",(g.owner_id,g.owner_id))
    return msx_action("none")

@app.route("/history.json")
def history_list():
    if not API_TOKEN:
        return jsonify({"error":"Configure authentication first"}),403
    with database() as db:
        rows = db.execute("SELECT metadata,state FROM watch_history WHERE owner_id=? AND updated>? ORDER BY updated DESC LIMIT 200",(g.owner_id,time.time()-180*86400)).fetchall()
    items = []
    for raw,state in rows:
        meta = json.loads(raw)
        items.append({"title":meta["title"],"image":meta["image"],"titleFooter":"Завершено" if state==2 else "Начато","selection":poster_selection(meta["title"],meta.get("year","")),"action":"content:" + action_url("/input",input=meta["title"])})
    if not items:
        items.append({"title":"История пока пуста"})
    else:
        items.append({"title":"Очистить историю","action":"panel:" + action_url("/history/confirm.json")})
    return jsonify({"type":"list","background":ui_backdrop_url(),"headline":"История просмотра","template":{"type":"separate","layout":"0,0,3,6","color":"#202d3f","imageFiller":"fit","imageOverlay":0,"imagePreload":False,"round":True},"items":items})

@app.route("/history/confirm.json")
def history_confirm():
    if not API_TOKEN:
        return jsonify({"error":"Configure authentication first"}),403
    return series_panel("Удалить всю историю?",[{"title":"Да, очистить","action":"execute:" + action_url("/history/clear")},{"title":"Отмена","action":"content:" + action_url("/history.json")}])

@app.route("/history/clear",methods=["POST"])
def history_clear():
    if not API_TOKEN:
        return jsonify({"error":"Configure authentication first"}),403
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("DELETE FROM watch_history WHERE owner_id=?",(g.owner_id,))
        db.execute("DELETE FROM playback_tickets WHERE owner_id=?",(g.owner_id,))
    return msx_action("content:" + action_url("/history.json"))

DEFAULT_CATALOG_URL = "https://www.kinovod.xyz"

def normalize_catalog_url(raw):
    raw = raw.strip()
    if not raw or len(raw)>253 or any(c.isspace() or ord(c)<32 for c in raw):
        raise ValueError("Укажите домен HTTPS без пути и параметров.")
    if "://" not in raw:
        raw = "https://" + raw
    try:
        p = urlsplit(raw)
        host = (p.hostname or "").encode("idna").decode("ascii").lower()
        if p.scheme != "https" or p.username is not None or p.password is not None or p.port is not None or p.path not in ("","/") or p.query or p.fragment or "?" in raw or "#" in raw:
            raise ValueError
        labels = host.split(".")
        if len(labels)<2 or len(host)>253 or not all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?",x) for x in labels) or not re.fullmatch(r"[a-z][a-z0-9-]{1,62}",labels[-1]):
            raise ValueError
        if host.endswith((".local",".localhost",".internal",".lan",".home",".test",".invalid",".onion")):
            raise ValueError
    except (ValueError,UnicodeError):
        raise ValueError("Допустим только публичный HTTPS-домен без порта, пути и параметров.") from None
    return "https://" + host

def check_catalog_dns(url):
    host = urlsplit(url).hostname
    try:
        results = socket.getaddrinfo(host,443,type=socket.SOCK_STREAM)
        ips = {ipaddress.ip_address(row[4][0].split("%")[0]) for row in results}
    except (OSError,ValueError):
        raise ValueError("Домен не разрешается в DNS. Адрес не изменён.") from None
    if not ips or any(not ip.is_global or ip.is_multicast for ip in ips):
        raise ValueError("Домен указывает на непубличный IP. Адрес не изменён.")

def get_domain():
    with database() as db:
        row = db.execute("SELECT value FROM settings WHERE key='catalog_url'").fetchone()
    return row[0] if row else DEFAULT_CATALOG_URL

def set_catalog_url(raw):
    url = normalize_catalog_url(raw)
    check_catalog_dns(url)
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute("SELECT value FROM settings WHERE key='catalog_url'").fetchone()
        old = row[0] if row else DEFAULT_CATALOG_URL
        if old != url:
            db.execute("INSERT INTO settings(key,value) VALUES('catalog_previous',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",(old,))
            db.execute("INSERT INTO settings(key,value) VALUES('catalog_url',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",(url,))
    return url

def rollback_catalog_url():
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute("SELECT value FROM settings WHERE key='catalog_previous'").fetchone()
        if not row:
            raise ValueError("Предыдущий адрес не сохранён.")
        previous = row[0]
        current = db.execute("SELECT value FROM settings WHERE key='catalog_url'").fetchone()
        check_catalog_dns(previous)
        db.execute("INSERT INTO settings(key,value) VALUES('catalog_url',?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",(previous,))
        db.execute("UPDATE settings SET value=? WHERE key='catalog_previous'",(current[0] if current else DEFAULT_CATALOG_URL,))
    return previous

def clean_title(title):
    if not title:
        return ""
    title = re.sub(r'\s+', ' ', title.strip())
    title = re.sub(r'[^\w\s\-\.а-яёА-ЯЁ]', '', title)
    return title.strip()

def scrape_movie_async(url, movie_id):
    """Асинхронный парсинг фильма"""
    logger.info(f"[ASYNC-PARSING] Начат парсинг {movie_id}")
    
    m3u8_requests = []
    title = "Фильм"
    stage = "browser_launch"
    diagnostic = {"http_status": None, "page_errors": 0, "failed_requests": 0, "load_timeout": False}

    try:
        with sync_playwright() as p:
            browser = p.chromium.launch(
                headless=True,
                chromium_sandbox=True,
                args=[
                    '--disable-dev-shm-usage',
                    '--disable-gpu'
                ]
            )
            stage = "browser_page"
            page = browser.new_page()
            def count_page_error(_error):
                diagnostic["page_errors"] += 1
            def count_request_failure(_request):
                diagnostic["failed_requests"] += 1
            page.on("pageerror", count_page_error)
            page.on("requestfailed", count_request_failure)

            # Перехват сетевых запросов
            def handle_request(request):
                if ".m3u8" in request.url:
                    if re.search(r'(master.*\.m3u8$|index.*\.m3u8$)', request.url):
                        m3u8_requests.append(request.url)

            page.on("request", handle_request)

            stage = "navigation"
            response = page.goto(url, timeout=30000, wait_until="domcontentloaded")
            diagnostic["http_status"] = response.status if response is not None else None
            if response is None or response.status >= 400:
                set_status(movie_id, "failed", {"reason": "page_http_error", "diagnostic": diagnostic})
                browser.close()
                return
            stage = "page_load"
            try:
                page.wait_for_load_state("load", timeout=8000)
            except PlaywrightTimeout:
                diagnostic["load_timeout"] = True
                logger.info("Page load timeout; continuing with available DOM")
            stage = "page_inspection"

            # Проверка DOM <video src>
            video_tags = page.query_selector_all("video[src]")
            for tag in video_tags:
                src = tag.get_attribute("src")
                if src and ".m3u8" in src:
                    m3u8_requests.append(src)

            page.wait_for_timeout(1000)
            title = clean_title(page.title() or "Фильм")
            browser.close()

        # Удаляем дубликаты
        unique_links = list(dict.fromkeys(m3u8_requests))
        
        if unique_links:
            set_status(movie_id, "completed", {"title": title, "links": unique_links})
            logger.info(f"[ASYNC-PARSING] Парсинг {movie_id} завершен успешно: {len(unique_links)} ссылок")
        else:
            set_status(movie_id, "failed", {"reason": "no_hls_detected", "diagnostic": diagnostic})
            logger.warning("No HLS detected for job %s: %s", movie_id, diagnostic)
            
    except Exception as e:
        logger.warning("Background job %s failed at %s: %s", movie_id, stage, type(e).__name__)
        reason = "browser_launch_failed" if stage == "browser_launch" else "navigation_failed" if stage == "navigation" else "browser_processing_failed"
        set_status(movie_id, "failed", {"reason": reason, "exception_type": type(e).__name__, "diagnostic": diagnostic})

def start_async_parsing(url, movie_id):
    with job_lock:
        entry = cache_get(movie_id)
        if not entry or entry["status"] == "completed" or movie_id in active_jobs:
            return False
        owner = entry["owner_id"]
        if len(active_jobs) >= MAX_BROWSER_JOBS + MAX_PENDING_JOBS:
            return False
        if sum(uid == owner for uid in active_jobs.values()) >= MAX_USER_JOBS:
            return False
        active_jobs[movie_id] = owner
        def run():
            try:
                current = cache_get(movie_id)
                if not current:
                    return
                set_status(movie_id, "parsing")
                scrape_movie_async(url, movie_id)
            except Exception as exc:
                logger.warning("Background job failed: %s", type(exc).__name__)
                set_status(movie_id, "failed")
            finally:
                with job_lock:
                    active_jobs.pop(movie_id, None)
        try:
            set_status(movie_id, "queued")
            executor.submit(run)
        except Exception:
            active_jobs.pop(movie_id, None)
            set_status(movie_id, "failed")
            raise
        return True

# --- Root endpoint ---
@app.route("/")
def root():
    return jsonify({
        "service": "Movie Search API",
        "status": "running",
        "endpoints": ["/input", "/search/<id>.json", "/video.json", "/health", "/msx-test.json", "/home.json", "/msx/start.json"]
    }), 200

PAIR_TTL = 600
DEVICE_TTL = 90 * 86400
pair_window = deque()
pair_lock = threading.Lock()

def pair_action(name="init"):
    return "content:request:interaction:" + name + "@" + BASE_URL + "/pair/plugin.html"

@app.route("/msx/start.json")
def msx_start():
    parameter = "content:" + action_url("/home.json") if g.access_token or not API_TOKEN else pair_action()
    return jsonify({"name":"Media Center","version":APP_VERSION,"parameter":parameter})

@app.route("/pair/plugin.html")
def pair_plugin():
    return send_from_directory(app.root_path,"pair.html",mimetype="text/html")

def pair_body():
    data = request.get_json(silent=True)
    return data if isinstance(data,dict) else {}

def pair_secret():
    secret = pair_body().get("secret")
    return secret if isinstance(secret,str) and 40 <= len(secret) <= 100 else None

@app.route("/pair/begin",methods=["POST"])
def device_begin():
    if not API_TOKEN or not request.is_json:
        return jsonify({"error":"Unavailable"}),403
    now = time.time()
    with pair_lock:
        stamp = time.monotonic()
        while pair_window and pair_window[0] <= stamp-60:
            pair_window.popleft()
        if len(pair_window)>=30:
            return jsonify({"error":"Try later"}),429,{"Retry-After":"60"}
        pair_window.append(stamp)
    secret = secrets.token_urlsafe(32)
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("DELETE FROM devices WHERE expires<=?",(now,))
        if db.execute("SELECT COUNT(*) FROM devices WHERE approved IS NULL").fetchone()[0]>=100:
            return jsonify({"error":"Try later"}),429
        for _ in range(20):
            code = f"{secrets.randbelow(1000000):06d}"
            if not db.execute("SELECT 1 FROM devices WHERE code=?",(code,)).fetchone():
                break
        else:
            return jsonify({"error":"Try later"}),503
        db.execute("INSERT INTO devices(id,secret_hash,code,created,expires) VALUES(?,?,?,?,?)",(uuid.uuid4().hex,token_hash(secret),code,now,now+PAIR_TTL))
    return jsonify({"state":"pending","secret":secret,"code":code,"expires_in":PAIR_TTL})

@app.route("/pair/status",methods=["POST"])
def device_status():
    secret=pair_secret()
    if not API_TOKEN or not secret:
        return jsonify({"error":"Invalid request"}),400
    now=time.time()
    with database() as db:
        row=db.execute("SELECT d.code,d.expires,d.approved,u.enabled FROM devices d LEFT JOIN users u ON u.id=d.owner_id WHERE d.secret_hash=? AND d.expires>?",(token_hash(secret),now)).fetchone()
    if not row or (row[2] is not None and row[3]!=1):
        return jsonify({"state":"expired"})
    if row[2] is not None:
        return jsonify({"state":"approved","expires_in":int(row[1]-now)})
    return jsonify({"state":"pending","code":row[0],"expires_in":int(row[1]-now)})

@app.route("/pair/logout",methods=["POST"])
def device_logout():
    secret=pair_secret()
    if not API_TOKEN or not secret:
        return jsonify({"error":"Invalid request"}),400
    with database() as db:
        db.execute("DELETE FROM devices WHERE secret_hash=?",(token_hash(secret),))
    return jsonify({"state":"expired"})

def approve_device(name,code):
    if not API_TOKEN or not re.fullmatch(r"[0-9]{6}",code):
        raise ValueError("Invalid pairing code")
    now=time.time()
    with database() as db:
        db.execute("BEGIN IMMEDIATE")
        user=db.execute("SELECT id FROM users WHERE name=? AND enabled=1",(name,)).fetchone()
        if not user:
            raise ValueError("Active user not found")
        if db.execute("SELECT COUNT(*) FROM devices WHERE owner_id=? AND approved IS NOT NULL AND expires>?",(user[0],now)).fetchone()[0]>=10:
            raise ValueError("Device limit reached")
        row=db.execute("SELECT id FROM devices WHERE code=? AND approved IS NULL AND expires>?",(code,now)).fetchone()
        if not row:
            raise ValueError("Code expired or already used")
        db.execute("UPDATE devices SET owner_id=?,approved=?,expires=?,code=NULL WHERE id=?",(user[0],now,now+DEVICE_TTL,row[0]))
    return row[0]

@app.cli.command("approve-device")
@click.argument("name")
@click.argument("code")
def approve_device_command(name,code):
    try:
        click.echo(approve_device(name,code))
    except ValueError as exc:
        raise click.ClickException(str(exc)) from exc

@app.cli.command("list-devices")
@click.argument("name")
def list_devices_command(name):
    with database() as db:
        rows=db.execute("SELECT d.id,d.expires FROM devices d JOIN users u ON u.id=d.owner_id WHERE u.name=? AND d.approved IS NOT NULL AND d.expires>? ORDER BY d.approved DESC",(name,time.time())).fetchall()
    for device_id,expiry in rows:
        click.echo(device_id+" expires "+datetime.fromtimestamp(expiry).isoformat())

@app.cli.command("revoke-device")
@click.argument("device_id")
def revoke_device_command(device_id):
    with database() as db:
        count=db.execute("DELETE FROM devices WHERE id=? AND approved IS NOT NULL",(device_id,)).rowcount
    if not count:
        raise click.ClickException("Device not found")
    click.echo("Device revoked")

def keyboard_action(language="ru"):
    # The MSX plugin replaces the literal {INPUT}; urlencode must not escape it.
    url = action_url("/input")
    url += ("&" if "?" in url else "?") + "input={INPUT}"
    return "content:request:interaction:" + url + "|default|" + language + "|Поиск фильма||||Введите название@https://msx.benzac.de/interaction/input.html"

@app.route("/home.json")
def home():
    # Keep the first screen local and fast: no catalog or TMDB HTTP requests.
    def tile(layout, title, icon, action, footer=""):
        return ui_control(layout,title,icon or "search",action)
    def screen(path):
        return "content:" + action_url(path)
    items = [
        tile("0,0,2,1","RU","search",keyboard_action()),
        tile("2,0,2,1","ENG","language",keyboard_action("en")),
        tile("4,0,4,1","Новинки","new-releases",screen("/new.json")),
        tile("8,0,4,1","Каталог","catalog",screen("/catalog.json"))
    ]
    recent = None
    saved = []
    candidate = None
    watched = set()
    home_bg=ui_backdrop_url()
    if API_TOKEN:
        with database() as db:
            recent = db.execute("SELECT metadata FROM watch_history WHERE owner_id=? AND state=1 AND updated>? ORDER BY updated DESC LIMIT 1",(g.owner_id,time.time()-180*86400)).fetchone()
            saved = db.execute("SELECT id,metadata FROM watchlist WHERE owner_id=? ORDER BY added DESC,id DESC LIMIT 3",(g.owner_id,)).fetchall()
            completed = db.execute("SELECT catalog_key,metadata FROM watch_history WHERE owner_id=? AND state=2",(g.owner_id,)).fetchall()
            done_keys={key for key,raw in completed}
            watched={(normalized(m.get("title")),str(m.get("year",""))[:4]) for key,raw in completed for m in [json.loads(raw)] if re.fullmatch(r"(?:19|20)\d{2}",str(m.get("year",""))[:4])}
            if not recent:
                for ident,key,raw in db.execute("SELECT id,catalog_key,metadata FROM watchlist WHERE owner_id=? ORDER BY added DESC,id DESC",(g.owner_id,)):
                    m=json.loads(raw)
                    if key not in done_keys and (normalized(m.get("title")),str(m.get("year",""))[:4]) not in watched:
                        candidate=("ХОЧУ ПОСМОТРЕТЬ",m,screen(f"/watchlist/{ident}.json"))
                        break
    if recent:
        m=json.loads(recent[0])
        candidate=("ПРОДОЛЖИТЬ ПРОСМОТР",m,"content:"+action_url("/input",input=m["title"]))
    elif candidate is None and os.getenv("TMDB_READ_TOKEN","").strip():
        try:
            for m in recent_titles("movie"):
                if (normalized(m.get("title")),str(m.get("year",""))[:4]) not in watched:
                    candidate=("НОВИНКА",m,screen(f"/new/movie/{m['id']}.json"))
                    break
        except Exception as exc:
            logger.warning("Home recommendations unavailable: %s",type(exc).__name__)
    if candidate:
        label,m,dest=candidate
        home_bg=film_background(m["title"],m.get("year",""),m.get("backdrop",""))
        description=(m.get("text") or "Откройте карточку фильма.").replace("{","(").replace("}",")")
        if len(description)>170:
            description=description[:170].rsplit(" ",1)[0]+"…"
        items.append({"type":"default","layout":"0,1,6,4","color":"#172b42","titleHeader":label,"headline":m["title"],"text":"{txt:msx-white:"+description+"}","image":m.get("image",""),"imageWidth":2.67,"imageFiller":"fit","imageOverlay":0,"round":True,"action":dest})
    else:
        items.append({"type":"default","layout":"0,1,6,4","color":"#24354a","titleHeader":"MEDIA CENTER","headline":"Что посмотрим сегодня?","text":"Откройте каталог или новинки.","action":screen("/catalog.json")})
    for n,(ident,raw) in enumerate(saved):
        m=json.loads(raw)
        items.append({"type":"separate","layout":f"{6+n*2},1,2,4","color":"#172b42",
                      "title":m["title"],"titleFooter":m.get("year",""),
                      "image":m.get("image",""),"imageFiller":"fit","imageOverlay":0,"imagePreload":False,"round":True,"selection":poster_selection(m["title"],m.get("year",""),m.get("backdrop","")),
                      "action":screen(f"/watchlist/{ident}.json")})
    shortcuts = [("Новые фильмы","new-releases","/new.json?kind=movie"),
                 ("Новые сериалы","tv","/new.json?kind=tv"),
                 ("Хочу посмотреть","bookmark","/watchlist.json")]
    for n in range(len(saved),3):
        title,icon,path=shortcuts[n]
        if path.startswith("/new.json?"):
            action="content:"+action_url("/new.json",kind=path.split("=")[1])
        elif not API_TOKEN:
            action=keyboard_action()
            title,icon="Поиск фильма","search"
        else:
            action=screen(path)
        items.append({"type":"separate","layout":f"{6+n*2},1,2,4","title":title,"color":"#172b42",
                      "image":icon_url(icon),"imageFiller":"fit","imageOverlay":0,"action":action})
    if API_TOKEN:
        items.extend([
            tile("0,5,3,1","Мой список","bookmark",screen("/watchlist.json")),
            tile("3,5,3,1","Избранное","star",screen("/favorites.json")),
            tile("6,5,3,1","История","history",screen("/history.json")),
            tile("9,5,3,1","Настройки","settings",screen("/preferences.json"))
        ])
    else:
        items.extend([tile("0,5,6,1","Новые фильмы","", "content:"+action_url("/new.json",kind="movie")),
                      tile("6,5,6,1","Проверка телевизора","build",screen("/msx-test.json"))])
    return jsonify({"type":"pages","headline":"Media Center • "+UI_BUILD,"background":home_bg,"pages":[{"action":"settings:rounded_style:1","items":focus_style(items)}]})

@app.route("/continue.json")
def continue_list():
    if not API_TOKEN:
        return jsonify({"error":"Configure authentication first"}),403
    with database() as db:
        rows = db.execute("SELECT metadata FROM watch_history WHERE owner_id=? AND state=1 AND updated>? ORDER BY updated DESC LIMIT 200",(g.owner_id,time.time()-180*86400)).fetchall()
    items = []
    for (raw,) in rows:
        meta = json.loads(raw)
        items.append({"title":meta["title"],"image":meta.get("image",""),"titleFooter":"Начато — позиция хранится на устройстве","selection":poster_selection(meta["title"],meta.get("year","")),"action":"content:" + action_url("/input",input=meta["title"])})
    return jsonify({"type":"pages","background":ui_backdrop_url(),"headline":"Продолжить просмотр","template":{"type":"separate","layout":"0,0,3,6","color":"#202d3f","imageFiller":"fit","imageOverlay":0,"imagePreload":False,"round":True},"items":items or [{"title":"Нет незавершённых просмотров"}]})

@app.route("/preferences.json")
def preferences():
    if not API_TOKEN:
        return jsonify({"error":"Configure authentication first"}),403
    return series_panel("Приватность и настройки",[
        {"title":"Оформление","action":"content:"+action_url("/ui/settings.json")},
        {"title":"История: до 200 записей / 180 дней"},
        {"title":"Позиция видео сохраняется на телевизоре"},
        {"title":"Очистить историю","action":"panel:" + action_url("/history/confirm.json")},
        {"title":"Открыть избранное","action":"content:" + action_url("/favorites.json")},
        {"title":"Проверка телевизора","action":"content:" + action_url("/msx-test.json")},
        {"title":"Отвязать телевизор","action":"panel:" + action_url("/pair/confirm.json")}
    ])

@app.route("/pair/confirm.json")
def pair_confirm():
    if not API_TOKEN:
        return jsonify({"error":"Unavailable"}),403
    return series_panel("Отвязать телевизор?",[{"title":"Да, выйти","action":pair_action("logout")},{"title":"Отмена","action":"content:" + action_url("/preferences.json")}])

# --- Health check ---
@app.route("/health")
def health_check():
    try:
        cleanup_expired()
        with database() as db:
            db.execute("SELECT id FROM movies LIMIT 1").fetchone()
        return jsonify({"status": "ok"}), 200
    except sqlite3.Error as exc:
        logger.warning("Database health check failed: %s", type(exc).__name__)
        return jsonify({"status": "unavailable"}), 503

# --- /input: поиск фильмов ---
@app.route("/input", methods=["GET", "POST"])
def input_handler():
    cleanup_expired()

    input_text = request.args.get("input", "") or request.form.get("input", "")
    session_id = uuid.uuid4().hex

    input_text = input_text.strip()
    if not input_text or len(input_text) > 200:
        return jsonify({"error": "Нет параметра input"}), 400

    domain = get_domain()
    search_url = f"{domain}/search"
    headers = {"User-Agent": "Mozilla/5.0"}

    films = []
    try:
        resp = requests.get(search_url, params={"query": input_text}, headers=headers, timeout=(3, 10))
        resp.raise_for_status()
        soup = BeautifulSoup(resp.text, "html.parser")

        for idx, item in enumerate(soup.select("ul.items.with_spacer li.item", limit=MAX_RESULTS), start=1):
            a_tag = item.select_one(".title a")
            poster_img = item.select_one(".poster img")
            year_el = item.select_one(".year")
            quality_el = item.select_one(".quality, .q")
            rating_el = item.select_one(".rating")

            if not a_tag or not a_tag.get("href"):
                continue

            title = a_tag.get_text(strip=True)
            link = urljoin(domain, a_tag["href"])
            poster = urljoin(domain, poster_img["src"]) if poster_img and poster_img.has_attr("src") else "https://via.placeholder.com/160x240"
            year = year_el.get_text(strip=True) if year_el else ""
            quality = quality_el.get_text(strip=True) if quality_el else ""
            rating = rating_el.get_text(strip=True) if rating_el else ""

            try:
                rating_val = float(rating.replace(",", "."))
            except (TypeError, ValueError):
                rating_val = 0.0

            footer_parts = [p for p in [year, quality, rating] if p]
            footer = ", ".join(footer_parts)

            if urlsplit(link).netloc != urlsplit(domain).netloc or urlsplit(link).scheme != "https":
                continue
            movie_id = cache_movie(link, rating or None, g.owner_id, session_id)

            films.append({
                "id": movie_id,
                "title": title,
                "image": poster,
                "titleFooter": footer,
                "rating_val": rating_val,
                "year": int(re.search(r"(?:19|20)\d{2}",year).group()) if re.search(r"(?:19|20)\d{2}",year) else 0,
                "quality_rank": next((rank for terms,rank in [(("2160","4k","uhd"),5),(("1080","bluray","bdrip"),4),(("720","web-dl","webrip"),3),(("dvd","hdtv"),2)] if any(term in quality.lower() for term in terms)),0)
            })
    except Exception as e:
        logger.warning("Metadata search failed: %s", type(e).__name__)
        return jsonify({"error": "Источник временно недоступен"}), 502

    # Sort metadata, with user-selectable alternatives; no playback changes.
    sort = request.args.get("sort","rating")
    if sort not in ("rating","year","quality"):
        sort = "rating"
    def normalized_title(value):
        return re.sub(r"[^\\w]+"," ",value.casefold().replace("ё","е")).strip()
    needle=normalized_title(input_text)
    def relevance(f):
        title=normalized_title(f["title"])
        return 3 if title==needle else 2 if title.startswith(needle+" ") else 1 if needle in title else 0
    films_sorted = sorted(films, key=lambda x: (relevance(x),x["rating_val"],x["year"]) if sort=="rating" else (x["year"],x["rating_val"]) if sort=="year" else (x["quality_rank"],x["rating_val"]), reverse=True)


    # готовим JSON
    items = []
    for f in films_sorted:
        items.append({
            "title": f["title"],
            "image": f["image"],
            "titleFooter": f["titleFooter"],
            "selection":poster_selection(f["title"],f["year"]),
            "action": "content:" + action_url(f"/search/{f['id']}.json")
        })

    response = {
        "type": "pages",
        "background": ui_backdrop_url(),
        "headline": input_text + " • " + str(len(items)) + (" • По году" if sort=="year" else " • По качеству" if sort=="quality" else ""),
        "template": {
            "type": "separate",
            "layout": "0,0,3,6",
            "color": "#202d3f",
            "imageFiller": "fit",
            "imageOverlay": 0,
            "imagePreload": False,
            "round": True
        },
        "items": items or [{
            "title": "Ничего не найдено",
            "image": "https://via.placeholder.com/160x240",
            "titleFooter": ""
        }]
    }
    if items:
        response["options"]={"items":[{"type":"button","layout":f"0,{n},6,1","title":label,"action":"content:"+action_url("/input",input=input_text,sort=value)} for n,(value,label) in enumerate([("rating","По релевантности"),("year","По году"),("quality","По качеству")]) if value!=sort]}
    return jsonify(response)

# --- /search/<id>.json: данные о фильме + запуск парсинга ---
@app.route("/search/<int:item_id>.json")
def search_film_details(item_id):
    entry = owned_movie(item_id)
    if not entry:
        return jsonify({"error": "Фильм не найден"}), 404

    link = entry["url"]
    if entry["detail_data"] is not None and entry["detail_data"].get("_series_revision") == 2:
        if entry["detail_data"].get("_series") is None and entry["status"] is None:
            start_async_parsing(link, item_id)
        return detail_response(entry["detail_data"], item_id)

    headers = {"User-Agent": "Mozilla/5.0"}
    try:
        resp = requests.get(link, headers=headers, timeout=(3, 10))
        resp.raise_for_status()
    except Exception as e:
        logger.warning("Metadata details failed: %s", type(e).__name__)
        return jsonify({"error": "Не удалось загрузить страницу"}), 502

    soup = BeautifulSoup(resp.text, "html.parser")

    # --- название ---
    title = soup.select_one("h1")
    title = title.get_text(strip=True) if title else ""
    if not title:
        return jsonify({"error": "Карточка недоступна или структура страницы изменилась"}), 502

    # --- оригинальное название ---
    alt_title_el = soup.select_one('.info_item .value[itemprop="alternativeHeadline"]')
    alt_title = alt_title_el.get_text(strip=True) if alt_title_el else title

    # --- страна, год, жанры ---
    country = ""
    year = ""
    genres = []
    
    for info in soup.select("div.info_item"):
        key = info.select_one(".key")
        val = info.select_one(".value")
        if not key or not val:
            continue
        key_text = key.get_text(strip=True).lower()
        if key_text == "страна":
            country = val.get_text(strip=True)
        elif key_text == "год":
            year = val.get_text(strip=True)
        elif key_text == "жанр":
            genres = [g.get_text(strip=True) for g in val.select('[itemprop="genre"]')]

    # --- постер ---
    poster = soup.select_one(".poster img")
    poster = urljoin(link, poster["src"]) if poster and poster.has_attr("src") else "https://via.placeholder.com/160x240"

    # --- рейтинг ---
    rating_element = soup.select_one(".rating")
    detail_rating = rating_element.get_text(strip=True) if rating_element else ""
    rating = entry.get("search_rating") or detail_rating or "нет данных"

    # --- описание ---
    description = soup.select_one('div.body[itemprop="description"]')
    description = description.get_text(strip=True) if description else "Описание отсутствует"


    # JSON в формате pages с новым action
    response = {
        "type": "pages",
        "headline": title,
        "pages": [
            {
                "headline": ", ".join([x for x in [alt_title, country, year] if x]),
                "items": [
                    {
                        "type": "default",
                        "layout": "0,0,8,6",
                        "headline": title,
                        "text": description,
                        "titleHeader": f"Жанры: {', '.join(genres) if genres else 'не указаны'}",
                        "title": f"Рейтинг: {rating}",
                        "titleFooter": f"{year}",
                        "image": poster,
                        "imageFiller": "cover",
                        "imageWidth": 4
                    }
                ]
            }
        ]
    }
    series = parse_series(soup, link)
    if series is not None:
        if not any(season["episodes"] for season in series["seasons"]) and os.environ.get("SERIES_TVMAZE_METADATA", "1") == "1":
            fallback = tvmaze_metadata(alt_title, year)
            if fallback is not None:
                series = fallback
        response["_series"] = series
    response["_series_revision"] = 2
    save_details(item_id, response)
    if series is None and entry["status"] is None:
        start_async_parsing(link, item_id)
    return detail_response(response, item_id)

def series_panel(headline, items):
    return jsonify({"type":"list","headline":headline,"template":{"type":"button","layout":"0,0,6,1","color":"msx-glass"},"items":items})

@app.route("/series/<int:item_id>.json")
def series_seasons(item_id):
    entry = owned_movie(item_id)
    details = entry.get("detail_data") if entry else None
    series = details.get("_series") if details else None
    if series is None:
        return jsonify({"error":"Сериал не найден"}),404
    items = []
    for season in series["seasons"]:
        label = "Спецвыпуски" if season["number"] == 0 else f"Сезон {season['number']}"
        count = len(season["episodes"])
        footer = f"Эпизодов в метаданных: {count}" if count else "Список эпизодов отсутствует"
        items.append({"title":label,"titleFooter":footer,"action":"content:" + action_url(f"/series/{item_id}/{season['number']}.json")})
    if not items:
        declared = series.get("declared_seasons")
        items = [{"title":f"Заявлено сезонов: {declared}" if declared is not None else "Количество сезонов неизвестно",
                  "titleFooter":"Источник не предоставил список сезонов"}]
    if series.get("metadata_source") == "TVmaze":
        items.append({"title":"Метаданные: TVmaze","titleFooter":"Список эпизодов не означает доступность видео"})
    return series_panel(details["headline"],items)

@app.route("/series/<int:item_id>/<int:season_number>.json")
def series_episodes(item_id, season_number):
    entry = owned_movie(item_id)
    details = entry.get("detail_data") if entry else None
    series = details.get("_series") if details else None
    season = next((x for x in series["seasons"] if x["number"] == season_number),None) if series is not None else None
    if season is None:
        return jsonify({"error":"Сезон не найден"}),404
    items = []
    for ep in season["episodes"]:
        name = ep.get("name","").replace("{","(").replace("}",")")
        items.append({"title":f"Серия {ep['number']}" + (f" — {name}" if name else ""),
                      "titleFooter":ep.get("airdate",""),
                      "action":"content:"+action_url(f"/series/{item_id}/{season_number}/{ep['number']}.json")})
    if not items:
        items = [{"title":"Список серий не предоставлен источником"}]
    return series_panel(f"Спецвыпуски" if season_number==0 else f"Сезон {season_number}", items)

@app.route("/series/<int:item_id>/<int:season_number>/<int:episode_number>.json")
def series_episode_detail(item_id, season_number, episode_number):
    entry=owned_movie(item_id)
    details=entry.get("detail_data") if entry else None
    series=details.get("_series") if details else None
    season=next((x for x in series["seasons"] if x["number"]==season_number),None) if series is not None else None
    ep=next((x for x in season["episodes"] if x["number"]==episode_number),None) if season else None
    if ep is None:
        return jsonify({"error":"Серия не найдена"}),404
    title=f"S{season_number:02d}E{episode_number:02d}"
    name=ep.get("name","").replace("{","(").replace("}",")")
    description=ep.get("description","").replace("{","(").replace("}",")")
    items=[{"title":title + (" — "+name if name else ""),"titleFooter":ep.get("airdate","")},
           {"title":description or "Описание эпизода отсутствует"},
           {"title":"Видеопоток для эпизода не настроен"},
           {"title":"К списку серий","action":"content:"+action_url(f"/series/{item_id}/{season_number}.json")}]
    if series.get("metadata_source")=="TVmaze":
        items.append({"title":"Метаданные: TVmaze"})
    return series_panel(details["headline"],items)

# --- /video.json: отдаём ссылки на видео ---
@app.route("/video.json")
def video_handler():
    item_id = request.args.get("id", type=int)
    if not item_id:
        return jsonify({"error": "Не указан параметр id"}), 400

    # Проверяем статус парсинга
    parse_status = owned_movie(item_id)
    if not parse_status:
        logger.warning(f"[VIDEO] Парсинг для {item_id} не найден")
        return jsonify({"error": "Парсинг не найден"}), 404

    if (parse_status.get("detail_data") or {}).get("_series") is not None:
        return series_seasons(item_id)

    if parse_status["status"] == "failed" and request.args.get("retry") != "1":
        reason = (parse_status.get("data") or {}).get("reason")
        messages = {"browser_launch_failed": "Не удалось запустить браузер", "navigation_failed": "Не удалось открыть страницу", "page_http_error": "Источник вернул ошибку HTTP", "no_hls_detected": "HLS не обнаружен при загрузке страницы", "browser_processing_failed": "Ошибка обработки в браузере"}
        return retry_panel(item_id, messages.get(reason, "Не удалось подготовить видео"), retry=True)
    if parse_status["status"] != "completed":
        start_async_parsing(parse_status["url"], item_id)
        return retry_panel(item_id, "Подготовка видео или ожидание очереди. Повторите через несколько секунд")

    if parse_status["status"] == "completed":
        data = parse_status["data"]
        if not data or not data.get("links"):
            return jsonify({"error": "Видео не найдено"}), 404

        # Формируем ответ
        props = playback_properties(parse_status)
        items = []
        for i, video_url in enumerate(data["links"], 1):
            items.append({
                "title": f"Качество {i}",
                "playerLabel": f"{data['title']} - Качество {i}",
                "action": f"video:{video_url}",
                "properties": props
            })

        response = {
            "type": "pages",
            "headline": "Videos",
            "template": {
                "tag": "Web",
                "type": "separate", 
                "layout": "0,0,2,4",
                "icon": "msx-white-soft:movie",
                "color": "msx-glass"
            },
            "items": items
        }
        
        logger.info(f"[VIDEO] Отдаём {len(items)} видео для {item_id}")
        return jsonify(response)

    return jsonify({"error": "Неизвестный статус парсинга"}), 500

@app.route("/status.json")
def diagnostic_status():
    with database() as db:
        rows = db.execute("SELECT COALESCE(status, 'new'), COUNT(*) FROM movies WHERE expires > ? GROUP BY status", (time.time(),)).fetchall()
    with metrics_lock:
        counts = dict(metrics)
    return jsonify({"status": "ok", "uptime_seconds": int(time.monotonic() - started_at), "http": counts, "cache_records_by_stored_status": dict(rows), "browser_job_limit": MAX_BROWSER_JOBS, "pending_job_limit": MAX_PENDING_JOBS, "counters_reset_on_restart": True})

@app.after_request
def after_request(response):
    with metrics_lock:
        metrics["requests"] += 1
        key = "http_" + str(response.status_code // 100) + "xx"
        if key in metrics:
            metrics[key] += 1
    if request.endpoint not in ("pair_plugin","device_begin","device_status","device_logout"):
        response.headers.add("Access-Control-Allow-Origin", os.environ.get("CORS_ORIGIN", "*"))
    response.headers["Cache-Control"] = "no-store"
    response.headers["Referrer-Policy"] = "no-referrer"
    response.headers.add("Access-Control-Allow-Headers", "Content-Type")
    response.headers.add("Access-Control-Allow-Methods", "GET,POST")
    return response

if __name__ == "__main__":
    port = int(os.environ.get("PORT", 5000))
    app.run(host="127.0.0.1", port=port)

@app.route("/catalog.json")
def catalog_view():
    kind=request.args.get("kind","movie")
    year=request.args.get("year","")
    country=request.args.get("country","")
    rating=request.args.get("rating","")
    sort=request.args.get("sort","popularity")
    page=request.args.get("page",1,type=int)
    state=dict(kind=kind,year=year,country=country,rating=rating,sort=sort,page=page)
    def dest(**updates):
        return "content:"+action_url("/catalog.json",**dict(state,**updates))
    def option(title,**updates):
        return {"title":title,"action":dest(page=1,**updates)}
    if not os.getenv("TMDB_READ_TOKEN","").strip():
        return series_panel("Каталог • "+UI_BUILD,[{"title":"TMDB ещё не подключён"},{"title":"Поиск по названию","action":keyboard_action()},{"title":"Главное меню","action":"content:"+action_url("/home.json")}])
    if request.args.get("view","filters")=="filters":
        choices=[option("Показать фильмы",kind="movie",view="results"),option("Показать сериалы",kind="tv",view="results"),option("Сбросить фильтры",year="",rating="",country="",sort="popularity",view="filters")]
        for value,label in [("","любой"),("2020","2020–2029"),("2010","2010–2019"),("2000","2000–2009"),("1990","1990–1999"),("1980","1980–1989")]:
            choices.append(option("Год: "+label+(" ✓" if year==value else ""),year=value,view="filters"))
        for value in ("","6","7","8","9"):
            choices.append(option("Рейтинг: "+(value+"+" if value else "любой")+(" ✓" if rating==value else ""),rating=value,view="filters"))
        for value,label in [("","любая"),("RU","Россия"),("US","США"),("GB","Великобритания"),("FR","Франция"),("DE","Германия"),("JP","Япония"),("KR","Южная Корея"),("IN","Индия"),("CN","Китай")]:
            choices.append(option("Страна: "+label+(" ✓" if country==value else ""),country=value,view="filters"))
        for value,label in [("popularity","Популярность"),("rating","Рейтинг"),("year","Год")]:
            choices.append(option("Сортировка: "+label+(" ✓" if sort==value else ""),sort=value,view="filters"))
        return series_panel("Каталог TMDB • "+UI_BUILD,choices)
    try:
        records,total=discover_titles(kind,year,country,rating,page,sort)
    except Exception as exc:
        logger.warning("Catalog unavailable: %s",type(exc).__name__)
        return series_panel("Каталог недоступен",[{"title":"Вернуться к фильтрам","action":dest(view="filters")}])
    items=[{"title":m["title"],"titleFooter":m["year"][:4]+" • "+m["rating"],"image":m["image"],"selection":poster_selection(m["title"],m["year"],m["backdrop"]),"action":"content:"+action_url("/input",input=m["title"])} for m in records]
    # The catalog shows independent metadata; a title search does not certify source availability.
    nav=[{"title":"Фильтры","action":dest(view="filters")}]
    if page>1: nav.append({"title":"Предыдущая страница","action":dest(view="results",page=page-1)})
    if page<total: nav.append({"title":"Следующая страница","action":dest(view="results",page=page+1)})
    return jsonify({"type":"pages","headline":f"Каталог TMDB • {page}/{total} • "+UI_BUILD,"compress":True,"background":ui_backdrop_url(),"template":{"type":"separate","layout":"0,0,2,4","imageFiller":"fit","imageOverlay":0,"round":True,"color":"#202d3f"},"items":items or [{"title":"Нет результатов"}],"options":{"type":"list","caption":"Фильтры / Menu","template":{"type":"button","layout":"0,0,6,1"},"items":nav}})

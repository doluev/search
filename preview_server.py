"""Isolated TV UI preview, no accounts or third-party catalog playback."""
import json
import os
import re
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
    return jsonify(status="ok", mode="tv-preview")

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
    data = read_json("library.json")
    data["headline"] = ("Поиск: " + q) if q else "Демонстрационный каталог"
    if q:
        matches = [i for i in data["items"] if q.casefold().replace("ё","е") in i["title"].casefold().replace("ё","е")]
        data["items"] = matches or [{"title":"Нет совпадений в демо","titleFooter":"Попробуйте Орбита или Маяк","action":"content:"+BASE+"/preview/library.json"}]
    return jsonify(data)

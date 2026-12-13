from preview_server import app, VERSION, BUILD
from urllib.parse import urlsplit
from unittest.mock import patch
from bs4 import BeautifulSoup
import preview_server
c=app.test_client()
assert c.get("/health").json["build"]==BUILD
assert BUILD in c.get("/preview/home.json?hero=new").json["headline"]
assert c.get("/msx/start.json").json["version"]==VERSION
for path in ("/input?demo=1", "/input?demo=1&density=8", "/input?demo=1&density=12", "/preview/library.json"):
    r=c.get(path).json
    assert r["compress"] is True
    assert BUILD in r["headline"]
    assert sum(i["type"]=="separate" for i in r["pages"][0]["items"])==10
    f=next(i for i in r["pages"][0]["items"] if i.get("selection",{}).get("headline")=="Фильтры")
    u=urlsplit(f["action"].removeprefix("content:"))
    opts=c.get(u.path+"?"+u.query).json
    assert any(i["title"].startswith("Страна: Россия") for i in opts["items"])
    assert not any("карточек" in i.get("title","") for i in opts["items"])
    assert sum(i["type"]=="separate" for i in r["pages"][1]["items"])==2
    for page in r["pages"]:
        cells=set()
        for item in page["items"]:
            x,y,w,h=map(int,item["layout"].split(","))
            assert x+w<=16 and y+h<=8
            if item["type"]=="separate":
                assert (w,h)==(3,4)
            for xx in range(x,x+w):
                for yy in range(y,y+h):
                    assert (xx,yy) not in cells
                    cells.add((xx,yy))
r=c.get("/input?demo=1&rating=9").json
assert sum(i["type"]=="separate" for p in r["pages"] for i in p["items"])==1
r=c.get("/input?demo=1&country=Россия&year=2020").json
assert sum(i["type"]=="separate" for p in r["pages"] for i in p["items"])==1
print("TV preview filters PASS",BUILD)

for mode,label in (("continue","ПРОДОЛЖИТЬ ПРОСМОТР"),("watchlist","ХОЧУ ПОСМОТРЕТЬ"),("new","НОВИНКА")):
    home=c.get("/preview/home.json?hero="+mode).json["pages"][0]["items"]
    assert home[3]["label"]=="Каталог"
    assert home[4]["titleHeader"]==label
fixture=BeautifulSoup("<ul class='items'>"+ "".join(f"<li class='item'><div class='title'><a href='/film/{i}'>Film {i}</a></div><div class='year'>2025</div><div class='rating'>8</div><div class='country'>Россия</div></li>" for i in range(12))+"</ul>","html.parser")
with patch.object(preview_server,"fetch_html",return_value=fixture):
    for path in ("/catalog.json","/catalog.json?section_name=new","/input?input=Film"):
        result=c.get(path).json
        assert sum(i["type"]=="separate" for i in result["pages"][0]["items"])==10
        assert sum(i["type"]=="separate" for i in result["pages"][1]["items"])==2
        assert any(i.get("title","").startswith("Film ") for i in result["pages"][0]["items"])
    assert "Киновод" in c.get("/catalog.json").json["headline"]
    assert c.get("/preview/home.json").json["pages"][0]["items"][4]["headline"]=="Film 0"
print("Primary catalog fixture PASS",BUILD)

# Regression: exercise the exact production HTTP-to-HTML path, not a pre-parsed soup.
from unittest.mock import MagicMock
response=MagicMock()
response.status_code=200
response.iter_content.return_value=iter(["<html><title>Кино</title></html>".encode("utf-8")])
response.__enter__.return_value=response
with patch.object(preview_server.requests,"get",return_value=response):
    assert preview_server.fetch_html(preview_server.SOURCE+"/").title.string=="Кино"

# Upstream errors must return MSX JSON instead of an HTTP 500.
with patch.object(preview_server,"home_rows",return_value=[]):
    boot=c.get("/preview/home.json")
    assert boot.status_code==200 and boot.json["pages"][0]["items"][4]["headline"]=="Открыть каталог"
with patch.object(preview_server,"source_rows",side_effect=TypeError("simulated parser error")):
    for path in ("/catalog.json","/input?input=broken"):
        result=c.get(path)
        assert result.status_code==200 and result.json["pages"][0]["items"]
print("HTTP parser and boot regression PASS",BUILD)

# Poster URL resolution and same-origin image response.
path="/storage/242x358/posters/2026/11/test123.jpg"
poster=BeautifulSoup(f"<img src='{path}'>","html.parser").img
assert preview_server.image_url(poster,preview_server.SOURCE)==preview_server.BASE+"/poster"+path
assert c.get("/poster/storage/other/test.jpg").status_code==404
response=MagicMock()
response.status_code=200
response.headers={"Content-Type":"image/jpeg"}
response.iter_content.return_value=iter([b"\xff\xd8\xff\xd9"])
response.__enter__.return_value=response
with patch.object(preview_server.requests,"get",return_value=response):
    result=c.get("/poster"+path)
    assert result.status_code==200 and result.mimetype=="image/jpeg"
    assert result.data==b"\xff\xd8\xff\xd9"
print("Poster delivery regression PASS",BUILD)

# Direct HLS adapter and movie card wiring; no upstream player extraction.
from tempfile import TemporaryDirectory
from pathlib import Path
import json
import preview_hls
hls="https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/bipbop_16x9_variant.m3u8"
with TemporaryDirectory() as temp:
    config=Path(temp)/"config.json"
    config.write_text(json.dumps({"streams":[{"title":"Film 0","year":"2025","url":hls}]}),encoding="utf-8")
    assert preview_hls.playback_action(" film  0 ","2025",config)=="video:"+hls
    assert preview_hls.playback_action("Film 0","2024",config) is None
    assert preview_hls.validate_hls_url("https://example.com/master.m3u8") is None
    assert preview_hls.validate_hls_url("https://user:pass@host.test/master.m3u8") is None
    assert preview_hls.validate_hls_url("https://host.test/video.mp4") is None
    card=c.get("/catalog.json").json["pages"][0]["items"][1]
    path=urlsplit(card["action"].removeprefix("content:")).path
    detail=BeautifulSoup("<h1>Film 0</h1>","html.parser")
    with patch.object(preview_hls,"CONFIG_PATH",config), patch.object(preview_server,"fetch_html",return_value=detail):
        result=c.get(path)
        assert result.status_code==200
        items=result.json["pages"][0]["items"]
        assert items[0]["action"]==items[-1]["action"]=="video:"+hls
        assert items[-1]["headline"]=="Смотреть"
    config.write_text('{"streams":[]}',encoding="utf-8")
    with patch.object(preview_hls,"CONFIG_PATH",config), patch.object(preview_server,"fetch_html",return_value=detail):
        result=c.get(path)
        assert result.status_code==200
        items=result.json["pages"][0]["items"]
        assert items[-1]["headline"]=="HLS не настроен"
        assert items[0]["action"].startswith("info:")
print("Configured HLS integration PASS",BUILD)

# Source-neutral discovery with synthetic authorized video HTML.
with TemporaryDirectory() as temp:
    config=Path(temp)/"config.json"
    cfg={"discovery":{"enabled":True,"page_origins":["https://media.test"],"media_origins":["https://media.test"]},"streams":[]}
    config.write_text(json.dumps(cfg),encoding="utf-8")
    page="https://media.test/film/1"
    markup=BeautifulSoup('<video><source src="/public/movie.m3u8" type="application/x-mpegURL"></video>',"html.parser")
    assert preview_hls.automatic_playback_action(markup,page,config)=="video:https://media.test/public/movie.m3u8"
    assert preview_hls.automatic_playback_action(markup,"https://other.test/film",config) is None
    blocked=BeautifulSoup('<video src="https://other.test/movie.m3u8"></video>',"html.parser")
    assert preview_hls.automatic_playback_action(blocked,page,config) is None
    cfg["discovery"]["enabled"]=False
    config.write_text(json.dumps(cfg),encoding="utf-8")
    assert preview_hls.automatic_playback_action(markup,page,config) is None
print("Public HLS markup discovery PASS",BUILD)

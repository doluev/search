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

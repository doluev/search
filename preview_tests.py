from preview_server import app, VERSION, BUILD
from urllib.parse import urlsplit
c=app.test_client()
assert c.get("/health").json["build"]==BUILD
assert BUILD in c.get("/preview/home.json").json["headline"]
assert c.get("/msx/start.json").json["version"]==VERSION
for path in ("/input?demo=1", "/input?demo=1&density=8", "/input?demo=1&density=12", "/catalog.json", "/preview/library.json"):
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
assert "Каталог" in c.get("/catalog.json").json["headline"]

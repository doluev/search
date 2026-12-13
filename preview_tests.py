from preview_server import app, VERSION, BUILD
from urllib.parse import urlsplit
c=app.test_client()
assert c.get("/health").json["build"]==BUILD
assert BUILD in c.get("/preview/home.json").json["headline"]
assert c.get("/msx/start.json").json["version"]==VERSION
for density in (8,12):
    r=c.get(f"/input?demo=1&density={density}").json
    assert r["compress"] is True
    assert BUILD in r["headline"]
    assert sum(i["type"]=="separate" for i in r["pages"][0]["items"])==density
    f=next(i for i in r["pages"][0]["items"] if i["title"]=="Фильтры")
    u=urlsplit(f["action"].removeprefix("content:"))
    opts=c.get(u.path+"?"+u.query).json
    assert any(i["title"].startswith("Страна: Россия") for i in opts["items"])
    for page in r["pages"]:
        cells=set()
        for item in page["items"]:
            x,y,w,h=map(int,item["layout"].split(","))
            assert x+w<=16 and y+h<=8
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

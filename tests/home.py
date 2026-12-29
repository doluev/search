import json
import os
import tempfile
import time
from urllib.parse import urlsplit, parse_qs

with tempfile.TemporaryDirectory() as d:
    os.environ["CACHE_DB"] = d + "/test.sqlite3"
    os.environ["MSX_API_TOKEN"] = "admin-test"
    os.environ["BASE_URL"] = "https://media.example.org"
    import server
    a,b = server.issue_user("a"),server.issue_user("b")
    client = server.app.test_client()
    for path in ("/home.json","/continue.json","/preferences.json"):
        assert client.get(path).status_code == 401
    start = client.get("/msx/start.json",query_string={"token":a}).json
    assert start["parameter"] == "content:https://media.example.org/home.json?token="+a
    page = client.get("/home.json",query_string={"token":a}).json
    items=page["pages"][0]["items"]
    assert len(items)==12
    for item,lang in zip(items[:2],("ru","en")):
        action=item["action"]
        assert "input={INPUT}" in action and "%7BINPUT%7D" not in action
        assert "token="+a in action
        assert "|default|"+lang+"|" in action
        assert action.endswith("@https://msx.benzac.de/interaction/input.html")
    for item in items[2:]:
        url=urlsplit(item["action"].removeprefix("content:"))
        assert parse_qs(url.query)["token"] == [a]
        assert client.get(url.path+"?"+url.query).status_code==200
    for item in items[:4]+items[-4:]:
        assert item["type"]=="control" and item["image"].endswith(".svg")
        u=urlsplit(item["image"])
        r=client.get(u.path)
        assert r.status_code==200 and r.mimetype=="image/svg+xml"
        assert "token=" not in item["image"]
    assert client.get("/ui/icon/unknown.svg").status_code==404
    controls=[i for i in items if i["type"]=="control"]
    for i in items:
        updates=i["selection"]["data"]["actions"]
        assert len(updates)==len(controls)
        active=[u for u in updates if u["data"]["image"].endswith("-active.svg")]
        assert len(active)==int(i["type"]=="control")
        if active:
            assert active[0]["action"]=="update:content:"+i["id"]
            assert "#42E4D2" in active[0]["data"]["label"]
            assert b"#42E4D2" in client.get(urlsplit(active[0]["data"]["image"]).path).data
    assert client.post("/ui/theme",query_string={"token":a,"theme":"minimal"}).status_code==200
    assert "minimal=1" in client.get("/home.json",query_string={"token":a}).json["background"]
    assert "minimal=1" not in client.get("/home.json",query_string={"token":b}).json["background"]
    assert client.post("/ui/theme",query_string={"token":a,"theme":"bad"}).status_code==400
    assert client.post("/ui/theme",query_string={"theme":"cinema"}).status_code==401
    assert client.post("/ui/theme",query_string={"token":a,"theme":"cinema"}).status_code==200
    assert client.get("/ui/settings.json",query_string={"token":a}).status_code==200
    from unittest.mock import patch
    with patch("server.find_backdrop",return_value="https://image.tmdb.org/t/p/w1280/demo.jpg"):
        u={"token":a,"title":"Film","year":"2020"}
        assert client.get("/ui/resolve-backdrop",query_string=u).json["response"]["data"]["url"].endswith("/demo.jpg")
        assert client.post("/ui/resolve-backdrop",query_string=u).status_code==200
    with patch("server.find_backdrop",return_value=""):
        assert client.get("/ui/resolve-backdrop",query_string=u).json["response"]["data"]["url"].endswith("/ui/backdrop.svg")
    assert client.get("/ui/resolve-backdrop",query_string={"title":"Film","year":"2020"}).status_code==401
    occupied=set()
    for item in items:
        x,y,w,h=map(int,item["layout"].split(","))
        assert x>=0 and y>=0 and x+w<=12 and y+h<=6
        for i in range(x,x+w):
            for j in range(y,y+h):
                assert (i,j) not in occupied
                occupied.add((i,j))
    assert len(occupied)==72
    with server.database() as db:
        owners=dict(db.execute("SELECT name,id FROM users"))
        now=time.time()
        for owner,key,title,state in [(owners["a"],"1","Unfinished",1),(owners["a"],"2","Finished",2),(owners["b"],"3","Other user",1)]:
            db.execute("INSERT INTO watch_history(owner_id,catalog_key,metadata,playback_id,session_time,updated,state) VALUES(?,?,?,?,?,?,?)",(owner,key,json.dumps({"title":title,"image":""}),key,now,now,state))
    assert [i["title"] for i in client.get("/continue.json",query_string={"token":a}).json["items"]] == ["Unfinished"]
    assert [i["title"] for i in client.get("/continue.json",query_string={"token":b}).json["items"]] == ["Other user"]
    with server.database() as db:
        db.execute("INSERT INTO watchlist(owner_id,catalog_key,metadata,added) VALUES(?,?,?,?)",(owners["a"],"saved",json.dumps({"title":"Private saved","year":"2026","image":"https://example.org/poster.jpg"}),now))
    ap=client.get("/home.json",query_string={"token":a}).json["pages"][0]["items"]
    bp=client.get("/home.json",query_string={"token":b}).json["pages"][0]["items"]
    assert any(i.get("headline")=="Unfinished" for i in ap)
    assert any(i.get("title")=="Private saved" for i in ap)
    assert not any(i.get("title")=="Private saved" for i in bp)
    assert any(i.get("headline")=="Other user" for i in bp)
    assert items[3]["label"]=="Каталог"
    with server.database() as db:
        db.execute("UPDATE watch_history SET state=2 WHERE owner_id=?",(owners["a"],))
    fallback=client.get("/home.json",query_string={"token":a}).json["pages"][0]["items"][4]
    assert fallback["titleHeader"]=="ХОЧУ ПОСМОТРЕТЬ" and fallback["headline"]=="Private saved"
    with server.database() as db:
        db.execute("DELETE FROM watchlist WHERE owner_id=?",(owners["a"],))
    os.environ["TMDB_READ_TOKEN"]="mock-token"
    with patch("server.recent_titles",return_value=[{"id":123,"title":"New release","year":"2026","image":""}]):
        fallback=client.get("/home.json",query_string={"token":a}).json["pages"][0]["items"][4]
        assert fallback["titleHeader"]=="НОВИНКА" and fallback["headline"]=="New release"
    os.environ.pop("TMDB_READ_TOKEN",None)
    print("MSX START, MENU, KEYBOARD PLACEHOLDER AND PRIVATE CONTINUE LIST: PASS",flush=True)

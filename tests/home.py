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
    for path in ("/home.json","/msx/start.json","/continue.json","/preferences.json"):
        assert client.get(path).status_code == 401
    start = client.get("/msx/start.json",query_string={"token":a}).json
    assert start["parameter"] == "content:https://media.example.org/home.json?token="+a
    page = client.get("/home.json",query_string={"token":a}).json
    assert len(page["items"]) == 7
    for item in page["items"][:2]:
        action = item["action"]
        assert "input={INPUT}" in action and "%7BINPUT%7D" not in action
        assert action.startswith("content:request:interaction:https://media.example.org/input?")
        assert "token="+a in action
        assert action.endswith("@https://msx.benzac.de/interaction/input.html")
    for item in page["items"][2:]:
        url = urlsplit(item["action"].removeprefix("panel:"))
        assert parse_qs(url.query)["token"] == [a]
        assert client.get(url.path+"?"+url.query).status_code == 200
    with server.database() as db:
        owners=dict(db.execute("SELECT name,id FROM users"))
        now=time.time()
        for owner,key,title,state in [(owners["a"],"1","Unfinished",1),(owners["a"],"2","Finished",2),(owners["b"],"3","Other user",1)]:
            db.execute("INSERT INTO watch_history(owner_id,catalog_key,metadata,playback_id,session_time,updated,state) VALUES(?,?,?,?,?,?,?)",(owner,key,json.dumps({"title":title,"image":""}),key,now,now,state))
    assert [i["title"] for i in client.get("/continue.json",query_string={"token":a}).json["items"]] == ["Unfinished"]
    assert [i["title"] for i in client.get("/continue.json",query_string={"token":b}).json["items"]] == ["Other user"]
    print("MSX START, MENU, KEYBOARD PLACEHOLDER AND PRIVATE CONTINUE LIST: PASS",flush=True)

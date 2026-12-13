import os,tempfile
from urllib.parse import urlsplit,parse_qs
from unittest.mock import patch,Mock
with tempfile.TemporaryDirectory() as d:
    os.environ["CACHE_DB"]=d+"/test.sqlite3"
    os.environ["MSX_API_TOKEN"]="admin-test"
    import server
    a,b=server.issue_user("a"),server.issue_user("b")
    with server.database() as db:
        owners=dict(db.execute("SELECT name,id FROM users"))
    client=server.app.test_client()
    def prepare(owner,token):
        mid=server.cache_movie("https://example.org/authorized-film","8.0",owners[owner])
        with patch("server.requests.get",return_value=Mock(text="<h1>Authorized sample</h1>")),patch("server.start_async_parsing"):
            assert client.get(f"/search/{mid}.json",query_string={"token":token}).status_code==200
        server.set_status(mid,"completed",{"title":"sample","links":["https://example.org/test.m3u8"]})
        r=client.get("/video.json",query_string={"id":mid,"token":token})
        assert r.status_code==200
        return mid,r.json["items"][0]["properties"]
    x,pa=prepare("a",a)
    y,pb=prepare("b",b)
    assert pa["resume:key"] != pb["resume:key"]
    assert client.get("/history.json",query_string={"token":a}).json["items"][0]["title"]=="История пока пуста"
    def callback(props,event,token=None):
        url=urlsplit(props["trigger:"+event].removeprefix("execute:service:silent:"))
        q={k:v[0] for k,v in parse_qs(url.query).items()}
        if token is not None:q["token"]=token
        return client.post(url.path,query_string=q)
    assert callback(pa,"start",b).status_code==404
    assert callback(pa,"start").status_code==200
    assert client.get("/history.json",query_string={"token":a}).json["items"][0]["titleFooter"]=="Начато"
    assert client.get("/history.json",query_string={"token":b}).json["items"][0]["title"]=="История пока пуста"
    assert "trigger:98%" in pa
    url=urlsplit(pa["trigger:98%"].removeprefix("shot:execute:service:silent:"))
    assert client.post(url.path+"?"+url.query).status_code==200
    assert callback(pa,"complete").status_code==200
    assert callback(pa,"start").status_code==200
    assert client.get("/history.json",query_string={"token":a}).json["items"][0]["titleFooter"]=="Завершено"
    a2=server.issue_user("a")
    z,pa2=prepare("a",a2)
    assert pa2["resume:key"]==pa["resume:key"]
    assert callback(pa,"start").status_code==401
    assert callback(pa2,"start").status_code==200
    assert client.get("/history.json",query_string={"token":a2}).json["items"][0]["titleFooter"]=="Начато"
    assert client.post("/history/clear",query_string={"token":a2}).status_code==200
    assert callback(pa2,"complete").status_code==404
    assert client.get("/history.json",query_string={"token":a2}).json["items"][0]["title"]=="История пока пуста"
    print("PLAYBACK EVENT HISTORY, OWNER ISOLATION, STABLE RESUME KEY, CLEAR: PASS",flush=True)

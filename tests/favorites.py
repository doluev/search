import json
import os
import tempfile
import time
from unittest.mock import patch, Mock
from urllib.parse import urlsplit, parse_qs

with tempfile.TemporaryDirectory() as d:
    os.environ["CACHE_DB"] = d + "/test.sqlite3"
    os.environ["MSX_API_TOKEN"] = "admin-test"
    import server
    token = server.issue_user("guest")
    stranger = server.issue_user("other")
    with server.database() as db:
        owner = db.execute("SELECT id FROM users WHERE name='guest'").fetchone()[0]
    mid = server.cache_movie("https://example.org/movie","8.5",owner)
    client = server.app.test_client()
    with patch("server.requests.get",return_value=Mock(text="<h1>Example</h1>")), patch("server.start_async_parsing"):
        r = client.get(f"/search/{mid}.json",query_string={"token":token})
        assert r.status_code == 200
        button = r.json["pages"][0]["items"][1]["action"]
        path = urlsplit(button.removeprefix("execute:"))
        assert parse_qs(path.query)["token"] == [token]
    assert client.get(path.path+"?"+path.query).status_code == 405
    assert client.post(path.path,query_string={"token":stranger}).status_code == 404
    for _ in range(2):
        r = client.post(path.path+"?"+path.query)
        assert r.json["response"]["data"]["action"].startswith("success:")
    with server.database() as db:
        fid, raw = db.execute("SELECT id,metadata FROM favorites WHERE owner_id=?", (owner,)).fetchone()
        assert db.execute("SELECT COUNT(*) FROM favorites").fetchone()[0] == 1
        assert token not in raw and "action" not in json.loads(raw)
        db.execute("UPDATE movies SET expires=? WHERE id=?", (time.time()-1,mid))
    server.cleanup_expired(force=True)
    assert server.cache_get(mid) is None
    rotated = server.issue_user("guest")
    assert client.get("/favorites.json",query_string={"token":token}).status_code == 401
    assert client.get("/favorites.json",query_string={"token":rotated}).json["items"][0]["title"] == "Example"
    assert client.get("/favorites.json",query_string={"token":stranger}).json["items"][0]["title"] == "Избранное пока пусто"
    assert client.get(f"/favorites/{fid}.json",query_string={"token":stranger}).status_code == 404
    assert client.post(f"/favorites/remove/{fid}",query_string={"token":stranger}).status_code == 404
    assert client.get(f"/favorites/{fid}.json",query_string={"token":rotated}).status_code == 200
    assert client.post(f"/favorites/remove/{fid}",query_string={"token":rotated}).status_code == 200
    assert client.get("/favorites.json",query_string={"token":rotated}).json["items"][0]["title"] == "Избранное пока пусто"
    print("FAVORITES DEDUPLICATION, EXPIRY SURVIVAL, ROTATION AND OWNER ISOLATION: PASS",flush=True)

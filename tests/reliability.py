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
    with server.database() as db:
        owner = db.execute("SELECT id FROM users WHERE name='guest'").fetchone()[0]
        assert db.execute("PRAGMA journal_mode").fetchone()[0].lower() == "wal"
    mid = server.cache_movie("https://example.org/film", "8.5", owner, "session")
    client = server.app.test_client()
    with patch("server.start_async_parsing"), patch("server.requests.get", return_value=Mock(text="<h1>Sample</h1>")) as get:
        a = client.get(f"/search/{mid}.json", query_string={"token":token})
        b = client.get(f"/search/{mid}.json", query_string={"token":token})
        assert a.status_code == b.status_code == 200 and a.json == b.json
        assert get.call_count == 1
        assert "action" not in server.cache_get(mid)["detail_data"]["pages"][0]["items"][0]
        new_token = server.issue_user("guest")
        assert client.get(f"/search/{mid}.json", query_string={"token":token}).status_code == 401
        r = client.get(f"/search/{mid}.json", query_string={"token":new_token})
        assert r.status_code == 200 and get.call_count == 1
        action = r.json["pages"][0]["items"][0]["action"]
        assert parse_qs(urlsplit(action.removeprefix("panel:")).query)["token"] == [new_token]
    print("DETAIL CACHE, TOKEN ROTATION AND TOKEN-FREE STORAGE: PASS", flush=True)
    bad = server.cache_movie("https://example.org/missing", owner_id=owner)
    with patch("server.start_async_parsing"), patch("server.requests.get", return_value=Mock(text="<html></html>")):
        assert client.get(f"/search/{bad}.json",query_string={"token":new_token}).status_code == 502
        assert server.cache_get(bad)["detail_data"] is None
    with server.database() as db:
        db.execute("UPDATE movies SET expires=? WHERE id=?", (time.time()-1, bad))
    assert server.cleanup_expired(force=True) == 1
    with server.database() as db:
        assert not db.execute("SELECT id FROM movies WHERE id=?", (bad,)).fetchone()
    assert client.get("/health").status_code == 200
    with patch.object(server, "DB_PATH", d + "/nonexistent/subdir/cache.sqlite3"):
        assert client.get("/health").status_code == 503
    print("CACHE EXPIRY, DATABASE HEALTH AND SOURCE ERROR: PASS", flush=True)

import concurrent.futures
import os
import tempfile
import threading
import time
from unittest.mock import patch, Mock
from urllib.parse import urlsplit, parse_qs

with tempfile.TemporaryDirectory() as d:
    os.environ["CACHE_DB"] = d + "/test.sqlite3"
    os.environ["MSX_API_TOKEN"] = "admin-test"
    import server
    a = server.issue_user("alice")
    b = server.issue_user("bob")
    barrier = threading.Barrier(2)
    def fake_search(url, **kwargs):
        name = kwargs["params"]["query"]
        barrier.wait(timeout=5)
        return Mock(text=f'<ul class="items with_spacer"><li class="item"><div class="title"><a href="/{name}">{name}</a></div><div class="rating">7.5</div></li></ul>')
    def search(pair):
        name, token = pair
        with server.app.test_client() as c:
            r = c.get("/input", query_string={"input":name,"token":token})
            assert r.status_code == 200
            item = r.json["items"][0]
            assert item["title"] == name
            url = urlsplit(item["action"].removeprefix("content:"))
            assert parse_qs(url.query)["token"] == [token]
            return int(url.path.split("/search/")[1].split(".")[0])
    with patch("server.requests.get", side_effect=fake_search):
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            ida, idb = list(pool.map(search, [("Alpha",a),("Beta",b)]))
    assert ida != idb
    ea, eb = server.cache_get(ida), server.cache_get(idb)
    assert ea["owner_id"] != eb["owner_id"] and ea["session_id"] != eb["session_id"]
    with server.app.test_client() as c:
        for own, other, token in [(ida,idb,a),(idb,ida,b)]:
            assert c.get(f"/search/{other}.json",query_string={"token":token}).status_code == 404
            assert c.get("/video.json",query_string={"id":other,"token":token}).status_code == 404
            assert c.get("/status.json",query_string={"token":token}).status_code == 403
            with patch("server.start_async_parsing"), patch("server.requests.get",return_value=Mock(text="<h1>Own</h1>")):
                assert c.get(f"/search/{own}.json",query_string={"token":token}).status_code == 200
        assert c.get(f"/search/{ida}.json",query_string={"token":"admin-test"}).status_code == 404
        rotated = server.issue_user("alice")
        assert c.get("/",query_string={"token":a}).status_code == 401
        assert c.get("/",query_string={"token":rotated}).status_code == 200
        assert server.revoke_user("alice")
        assert c.get("/",query_string={"token":rotated}).status_code == 401
        assert c.get("/",query_string={"token":b}).status_code == 200
        with patch.object(server,"USER_REQUEST_LIMIT",1):
            assert c.get("/video.json",query_string={"id":idb,"token":b}).status_code == 429
    print("PARALLEL SEARCH, OWNER ISOLATION, TOKEN ROTATION/REVOCATION, RATE LIMIT: PASS",flush=True)
    release = threading.Event()
    entered = threading.Event()
    seen = []
    def fake_job(url, movie_id):
        seen.append(movie_id)
        entered.set()
        assert release.wait(5)
        server.set_status(movie_id,"completed",{"title":"fixture","links":["https://example.org/test"]})
    x = server.cache_movie("https://example.org/a", owner_id="one")
    y = server.cache_movie("https://example.org/b", owner_id="two")
    z = server.cache_movie("https://example.org/c", owner_id="two")
    with patch("server.scrape_movie_async",side_effect=fake_job), patch.object(server,"MAX_USER_JOBS",1):
        try:
            assert server.start_async_parsing("https://example.org/a",x)
            assert entered.wait(3)
            assert server.start_async_parsing("https://example.org/b",y)
            assert server.cache_get(y)["status"] == "queued"
            assert not server.start_async_parsing("https://example.org/b",y)
            assert not server.start_async_parsing("https://example.org/c",z)
        finally:
            release.set()
        deadline = time.monotonic()+5
        while server.active_jobs and time.monotonic()<deadline:
            time.sleep(.05)
        assert not server.active_jobs and seen == [x,y]
        assert server.cache_get(y)["status"] == "completed"
    print("BOUNDED BACKGROUND QUEUE AND DUPLICATE PROTECTION: PASS",flush=True)

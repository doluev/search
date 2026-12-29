import os,tempfile,datetime
from unittest.mock import patch,Mock
with tempfile.TemporaryDirectory() as d:
    os.environ["CACHE_DB"]=d+"/test.sqlite3"
    os.environ["MSX_API_TOKEN"]="admin-test"
    os.environ["TMDB_READ_TOKEN"]="fixture-only"
    import server
    a,b=server.issue_user("a"),server.issue_user("b")
    with server.database() as db:
        owner=db.execute("SELECT id FROM users WHERE name='a'").fetchone()[0]
    c=server.app.test_client()
    q={"token":a}
    assert c.get("/watchlist.json").status_code==401
    mid=server.cache_movie("https://example.org/film","7",owner)
    with patch("server.requests.get",return_value=Mock(text="<h1>Sample</h1>")),patch("server.start_async_parsing"):
        assert c.get(f"/search/{mid}.json",query_string=q).status_code==200
    assert c.get(f"/watchlist/add/{mid}",query_string=q).status_code==405
    assert c.post(f"/watchlist/add/{mid}",query_string={"token":b}).status_code==404
    for _ in range(2):
        assert c.post(f"/watchlist/add/{mid}",query_string=q).status_code==200
    assert len(c.get("/watchlist.json",query_string=q).json["items"])==1
    assert c.get("/favorites.json",query_string=q).json["items"][0]["title"]=="Избранное пока пусто"
    assert c.get("/watchlist.json",query_string={"token":b}).json["items"][0]["title"]=="Список пока пуст"
    now=datetime.date.today().isoformat()
    row={"id":123,"title":"New film","release_date":now,"poster_path":"/a.jpg","vote_count":4,"vote_average":7.5}
    response=Mock(status_code=200);response.json.return_value={"results":[row,{**row,"id":124,"adult":True},{**row,"id":125,"release_date":"2099-01-01"}]}
    with patch("recommendations.requests.get",return_value=response) as req:
        r=c.get("/new.json",query_string={**q,"kind":"movie"})
        assert [x["title"] for x in r.json["items"]]==["New film"]
        assert c.get("/new/movie/123.json",query_string=q).status_code==200
        assert c.post("/new/movie/123/save",query_string=q).status_code==200
        assert req.call_count==1
        assert req.call_args.kwargs["headers"]["Authorization"]=="Bearer fixture-only"
        assert "fixture-only" not in str(r.json)
    with server.database() as db:
        rows=db.execute("SELECT id,metadata FROM watchlist WHERE owner_id=?",(owner,)).fetchall()
        assert len(rows)==2
        fid=rows[0][0]
    assert c.post(f"/watchlist/remove/{fid}",query_string={"token":b}).status_code==404
    assert c.post(f"/watchlist/remove/{fid}",query_string=q).status_code==200
    assert len(c.get("/watchlist.json",query_string=q).json["items"])==1
    print("WATCHLIST ISOLATION, DEDUP, INDEPENDENT RELEASE METADATA AND CACHE: PASS",flush=True)

# Match on both exact title and year; ambiguity falls back to the default art.
from recommendations import find_backdrop
from unittest.mock import Mock, patch
os.environ["TMDB_READ_TOKEN"]="test-token"
row={"media_type":"movie","id":123,"title":"Exact Test","release_date":"2020-01-01","backdrop_path":"/test.jpg"}
with patch("recommendations.requests.get",return_value=Mock(status_code=200,json=lambda:{"results":[row]})) as req:
    assert find_backdrop("Exact Test","2020")=="https://image.tmdb.org/t/p/w1280/test.jpg"
    assert find_backdrop("Exact Test","2020")=="https://image.tmdb.org/t/p/w1280/test.jpg"
    assert req.call_count==1
    assert find_backdrop("Exact Test","2021")==""
with patch("recommendations.requests.get",return_value=Mock(status_code=200,json=lambda:{"results":[dict(row,release_date="2022-01-01"),dict(row,id=456,release_date="2022-01-01")]})):
    assert find_backdrop("Exact Test","2022")==""

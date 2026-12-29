import json
import os
import tempfile
from unittest.mock import patch, Mock
from urllib.parse import urlsplit, parse_qs
from bs4 import BeautifulSoup
from series_metadata import parse_series
sample = {"@context":"https://schema.org","@type":"TVSeries","name":"Example series","numberOfSeasons":2,"containsSeason":[{"@type":"TVSeason","seasonNumber":2,"episode":[{"episodeNumber":3,"name":"Third"},{"episodeNumber":1,"name":"First"}]},{"@type":"TVSeason","seasonNumber":1,"episode":[{"episodeNumber":1,"name":"Pilot"}]}]}
html = "<h1>Example series</h1><script type='application/ld+json'>" + json.dumps(sample) + "</script>"
assert parse_series(BeautifulSoup("<h1>Film</h1>","html.parser")) is None
assert parse_series(BeautifulSoup(html,"html.parser"))["seasons"][1]["episodes"][0]["number"] == 1
with tempfile.TemporaryDirectory() as d:
    os.environ["CACHE_DB"] = d + "/test.sqlite3"
    os.environ["MSX_API_TOKEN"] = "admin-test"
    import server
    token = server.issue_user("guest")
    stranger = server.issue_user("other")
    with server.database() as db:
        owner = db.execute("SELECT id FROM users WHERE name='guest'").fetchone()[0]
    mid = server.cache_movie("https://example.org/series", "8.0", owner)
    client = server.app.test_client()
    with patch("server.requests.get",return_value=Mock(text=html)), patch("server.start_async_parsing") as job:
        result = client.get(f"/search/{mid}.json",query_string={"token":token})
        assert result.status_code == 200 and "_series" not in result.json
        assert not job.called
        action = result.json["pages"][0]["items"][0]["action"]
        path = urlsplit(action.removeprefix("content:"))
        assert parse_qs(path.query)["token"] == [token]
        seasons = client.get(path.path+"?"+path.query)
        assert [x["title"] for x in seasons.json["items"]] == ["Сезон 1","Сезон 2"]
        episodes = client.get(f"/series/{mid}/2.json",query_string={"token":token})
        assert [x["title"] for x in episodes.json["items"]] == ["Серия 1 — First","Серия 3 — Third"]
        assert client.get(f"/series/{mid}/2.json",query_string={"token":stranger}).status_code == 404
        assert client.get(f"/series/{mid}/99.json",query_string={"token":token}).status_code == 404
        assert client.get("/video.json",query_string={"id":mid,"token":token}).json == seasons.json
        assert not job.called
    print("SERIES METADATA, SORTED SEASONS/EPISODES, OWNER ISOLATION: PASS",flush=True)

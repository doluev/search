import json
import unittest
from unittest.mock import Mock
from bs4 import BeautifulSoup
from series_metadata import parse_series, tvmaze_metadata


def soup(data):
    return BeautifulSoup('<script type="application/ld+json">'+json.dumps(data)+'</script>',"html.parser")


class SeriesMetadataTests(unittest.TestCase):
    def test_movie_and_unstructured_serial(self):
        empty=BeautifulSoup("<h1>Test</h1>","html.parser")
        self.assertIsNone(parse_series(empty,"https://catalog.test/film/1"))
        self.assertEqual(parse_series(empty,"https://catalog.test/serial/1")["seasons"],[])
        self.assertEqual(parse_series(empty,"https://catalog.test/tv_show/1")["seasons"],[])

    def test_sparse_season_numbers_and_refs(self):
        data={"@graph":[
            {"@type":"TVSeries","numberOfSeasons":2,"containsSeason":[{"@id":"#s3"},{"@id":"#s1"}]},
            {"@id":"#s3","@type":"TVSeason","seasonNumber":3,"episode":[{"@id":"#e7"}]},
            {"@id":"#s1","@type":"TVSeason","seasonNumber":1,"episode":[{"episodeNumber":2},{"episodeNumber":1}]},
            {"@id":"#e7","@type":"TVEpisode","episodeNumber":7,"name":"Seven"}
        ]}
        result=parse_series(soup(data))
        self.assertEqual([s["number"] for s in result["seasons"]],[1,3])
        self.assertEqual([e["number"] for e in result["seasons"][0]["episodes"]],[1,2])
        self.assertEqual(result["seasons"][1]["episodes"][0]["name"],"Seven")

    def test_no_invented_seasons(self):
        data={"@type":"TVSeries","numberOfSeasons":5}
        result=parse_series(soup(data))
        self.assertEqual(result["declared_seasons"],5)
        self.assertEqual(result["seasons"],[])

    def test_tvmaze_exact_match(self):
        search=Mock()
        search.json.return_value=[{"show":{"id":17,"name":"Example","premiered":"2022-01-01"}}]
        episodes=Mock()
        episodes.json.return_value=[
            {"season":2,"number":3,"name":"Third","airdate":"2023-01-01"},
            {"season":1,"number":1,"name":"First"},
            {"season":2,"number":None}
        ]
        session=Mock()
        session.get.side_effect=[search,episodes]
        result=tvmaze_metadata("Example","2022",session=session)
        self.assertEqual(result["metadata_source"],"TVmaze")
        self.assertEqual(result["declared_episodes"],2)
        self.assertEqual([s["number"] for s in result["seasons"]],[1,2])
        session=Mock()
        session.get.return_value=search
        self.assertIsNone(tvmaze_metadata("Example","2023",session=session))
        self.assertEqual(session.get.call_count,1)


if __name__=="__main__":
    unittest.main()

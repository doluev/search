import unittest
from unittest.mock import patch
from tinybrowser_probe import FILM, ProbeError, choose_playlists, parse_manifest, scrape_open_film

HOST = "https://example.test/"

def media(seconds, extra=""):
    return ('#EXTM3U\n' + extra + f'\n#EXTINF:{seconds},\nsegment.ts\n#EXT-X-ENDLIST\n').encode()

class ManifestTests(unittest.TestCase):
    def test_signed_query_url(self):
        url = HOST + 'main.m3u8?temporary_token=hidden'
        self.assertEqual(parse_manifest(url, media(888)).url, url)
    def test_ad_is_not_film(self):
        self.assertIsNone(parse_manifest(HOST+'ad.m3u8', media(30)))
    def test_encrypted_rejected(self):
        self.assertIsNone(parse_manifest(HOST+'film.m3u8', media(888, '#EXT-X-KEY:METHOD=AES-128,URI="secret"')))
    def test_none_allowed(self):
        self.assertIsNotNone(parse_manifest(HOST+'film.m3u8', media(888, '#EXT-X-KEY:METHOD=NONE')))
    def test_live_rejected(self):
        self.assertIsNone(parse_manifest(HOST+'live.m3u8', b'#EXTM3U\n#EXTINF:888,\nseg.ts'))
    def test_invalid_duration(self):
        self.assertIsNone(parse_manifest(HOST+'bad.m3u8', media('nan')))
    def test_plain_html_rejected(self):
        self.assertIsNone(parse_manifest(HOST+'bad.m3u8', b'<html>403</html>'))
    def test_matching_master(self):
        m = parse_manifest(HOST+'master.m3u8', b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nvariant.m3u8')
        v = parse_manifest(HOST+'variant.m3u8', media(888))
        self.assertEqual(choose_playlists({m.url:m, v.url:v}), [m.url, v.url])
    def test_unmatched_master_not_returned(self):
        m = parse_manifest(HOST+'master.m3u8', b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nvariant.m3u8')
        self.assertEqual(choose_playlists({m.url:m}), [])
    def test_no_non_https(self):
        self.assertIsNone(parse_manifest('http://example.test/f.m3u8', media(888)))
    def test_no_arbitrary_film(self):
        with self.assertRaises(ProbeError): scrape_open_film('https://www.kinovod.xyz/film/other')
    def test_missing_secret(self):
        with patch.dict('os.environ', {'TINYFISH_API_KEY':''}):
            with self.assertRaisesRegex(ProbeError, 'Missing TINYFISH_API_KEY'): scrape_open_film(FILM)

if __name__ == '__main__': unittest.main()

import unittest
from unittest.mock import patch
from types import SimpleNamespace
from tinybrowser_probe import FILM, ProbeError, choose_playlists, parse_manifest, scrape_open_film, choose_master_candidates, remember_redirects, request_redirect_chain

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
    def test_master_only_across_redirects(self):
        original = HOST+"child.m3u8?auth=a"
        middle = HOST+"intermediate.m3u8?auth=b"
        effective = "https://cdn.example.test/quality.m3u8?auth=c"
        m = parse_manifest(HOST+"master.m3u8", ("#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\n"+original).encode())
        v = parse_manifest(effective, media(888))
        redirects = {}
        remember_redirects(redirects, (original, middle, effective))
        candidate=choose_master_candidates({m.url:m,v.url:v},redirects)[0]
        self.assertEqual({k:v for k,v in candidate.items() if k!="qualities"},
                         {"url":m.url,"kind":"master","seconds":888,"variants":1,"confirmed_variants":1})
        self.assertIn(effective,candidate["qualities"][0]["playlist"])
        self.assertNotIn(original,candidate["qualities"][0]["playlist"])
        self.assertEqual(choose_master_candidates({v.url:v}, redirects), [])
    def test_exact_token_no_guess(self):
        m = parse_manifest(HOST+"master.m3u8", b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nchild.m3u8?auth=a')
        v = parse_manifest(HOST+"child.m3u8?auth=b", media(888))
        self.assertEqual(choose_master_candidates({m.url:m,v.url:v}), [])
    def test_ambiguous_redirect_rejected(self):
        child=HOST+"child.m3u8"
        one=HOST+"one.m3u8"; two=HOST+"two.m3u8"
        m=parse_manifest(HOST+"master.m3u8", b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nchild.m3u8')
        v=parse_manifest(one,media(888)); redirects={}
        remember_redirects(redirects,(child,one))
        remember_redirects(redirects,(child,two))
        self.assertEqual(choose_master_candidates({m.url:m,v.url:v},redirects),[])
    def test_effective_master_base(self):
        url="https://cdn.example.test/path/master.m3u8"
        m=parse_manifest(url,b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nchild.m3u8')
        v=parse_manifest("https://cdn.example.test/path/child.m3u8",media(888))
        self.assertEqual(choose_master_candidates({m.url:m,v.url:v})[0]["url"],url)
    def test_ad_child_cannot_validate_master(self):
        m=parse_manifest(HOST+"master.m3u8",b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nad.m3u8')
        self.assertIsNone(parse_manifest(HOST+"ad.m3u8",media(20)))
        full=parse_manifest(HOST+"unrelated.m3u8",media(888))
        self.assertEqual(choose_master_candidates({m.url:m,full.url:full}),[])
    def test_variant_evidence_counts(self):
        m=parse_manifest(HOST+"master.m3u8",b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\na.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=2000000\nb.m3u8')
        a=parse_manifest(HOST+"a.m3u8",media(888))
        c=choose_master_candidates({m.url:m,a.url:a})[0]
        self.assertEqual((c["confirmed_variants"],c["variants"]),(1,2))
    def test_request_chain_and_bad_scheme(self):
        orig=SimpleNamespace(url=HOST+"start.m3u8",redirected_from=None)
        final=SimpleNamespace(url=HOST+"final.m3u8",redirected_from=orig)
        self.assertEqual(request_redirect_chain(final),(orig.url,final.url))
        orig.url="http://example.test/unsafe.m3u8"
        self.assertEqual(request_redirect_chain(final),())
    def test_quality_master_preserves_audio_and_codecs(self):
        raw=b'#EXTM3U\n#EXT-X-VERSION:4\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",URI="audio/main.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720,CODECS="avc1.4d401f,mp4a.40.2",AUDIO="aud"\n720.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080\n1080.m3u8'
        m=parse_manifest(HOST+"path/master.m3u8",raw)
        v=parse_manifest(HOST+"path/720.m3u8",media(888))
        q=choose_master_candidates({m.url:m,v.url:v})[0]["qualities"][0]
        self.assertEqual(q["height"],720)
        self.assertEqual(q["codecs"],"avc1.4d401f,mp4a.40.2")
        self.assertIn(HOST+"path/audio/main.m3u8",q["playlist"])
        self.assertIn(HOST+"path/720.m3u8",q["playlist"])
        self.assertNotIn("1080.m3u8",q["playlist"])
        self.assertEqual(len(parse_manifest(m.url,q["playlist"].encode()).variants),1)
    def test_quality_missing_referenced_audio_group_refused(self):
        m=parse_manifest(HOST+"master.m3u8",b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,AUDIO="missing"\nvideo.m3u8')
        v=parse_manifest(HOST+"video.m3u8",media(888))
        self.assertEqual(choose_master_candidates({m.url:m,v.url:v}),[])
    def test_no_non_https(self):
        self.assertIsNone(parse_manifest('http://example.test/f.m3u8', media(888)))
    def test_no_arbitrary_film(self):
        with self.assertRaises(ProbeError): scrape_open_film('https://www.kinovod.xyz/film/other')
    def test_missing_secret(self):
        with patch.dict('os.environ', {'TINYFISH_API_KEY':''}):
            with self.assertRaisesRegex(ProbeError, 'Missing TINYFISH_API_KEY'): scrape_open_film(FILM)

if __name__ == '__main__': unittest.main()

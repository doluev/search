import os
import time
import unittest
from unittest.mock import patch
from types import SimpleNamespace
import jwt
from cryptography.hazmat.primitives.asymmetric import rsa

os.environ.update(MSX_TEST_TOKEN="fake-test-token-123456789", MSX_TEST_PIN="12345678",
                  MSX_TEST_EXPIRES_AT="9999999999", TINYFISH_API_KEY="fake")
import app
import bridge_auth as auth

class AuthTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.key=rsa.generate_private_key(public_exponent=65537,key_size=2048)
        cls.badkey=rsa.generate_private_key(public_exponent=65537,key_size=2048)
    def token(self,key=None,**changes):
        now=int(time.time())
        claims=dict(auth.EXPECTED,iss=auth.ISSUER,aud=auth.AUDIENCE,sub="test",
                    exp=now+120,nbf=now-1,iat=now-1,run_id="123",run_attempt="1",event_name="push")
        claims.update(changes)
        return "Bearer "+jwt.encode(claims,key or self.key,algorithm="RS256",headers={"kid":"test-key"})
    def test_strict_identity(self):
        with patch.object(auth.JWKS,"get_signing_keys",return_value=[SimpleNamespace(key_id="test-key",key=self.key.public_key())]):
            self.assertEqual(auth.authenticate(self.token()),"123.1")
            for bad in [self.token(aud="wrong"),self.token(ref="refs/heads/main"),
                        self.token(repository_id="0"),self.token(workflow_ref="wrong"),
                        self.token(key=self.badkey),self.token(exp=int(time.time())-30),
                        self.token(event_name="pull_request")]:
                with self.assertRaises(Exception): auth.authenticate(bad)

class BridgeTest(unittest.TestCase):
    def setUp(self):
        app.JOBS.clear()
        app.BRIDGE_RUNS.clear()
    def test_bridge_freshness_and_replay(self):
        self.assertEqual(app.accept_bridge("100.1",{"event":"begin"})[1],200)
        jid=app.BRIDGE_RUNS["100.1"]
        self.assertEqual(app.accept_bridge("200.1",{"event":"begin"})[1],409)
        links=[{"url":"https://example.test/m.m3u8?temporary_token=x","kind":"master",
                "seconds":888,"variants":3,"confirmed_variants":1,
                "qualities":[{"height":720,"bandwidth":2000000,"seconds":888,"codecs":"",
                  "playlist":"#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720\nhttps://example.test/v.m3u8?temporary_token=y\n"}]}]
        variant={"url":"https://example.test/v.m3u8?temporary_token=y","kind":"film-length-vod","seconds":888}
        ready={"event":"ready","links":links,"captured":time.time()}
        self.assertEqual(app.accept_bridge("100.2",ready)[1],404)
        self.assertEqual(app.accept_bridge("100.1",dict(ready,captured=time.time()-60))[1],400)
        self.assertEqual(app.accept_bridge("100.1",dict(ready,links=[variant]))[1],400)
        self.assertEqual(app.accept_bridge("100.1",dict(ready,links=links+[variant]))[1],400)
        for bad in (dict(links[0],seconds=30),dict(links[0],seconds=float("nan")),
                    dict(links[0],confirmed_variants=0),dict(links[0],confirmed_variants=4),
                    dict(links[0],url="https://example.test/segment.ts")):
            self.assertEqual(app.accept_bridge("100.1",dict(ready,links=[bad]))[1],400)
        self.assertEqual(app.accept_bridge("100.1",ready)[1],200)
        p=app.bridge_menu()
        self.assertIn("quality-",p["items"][0]["action"])
        self.assertIn("video:resolve:",app.quality_page(jid,0)["items"][0]["action"])
        self.assertNotIn("temporary_token",str(p))
        self.assertIn("master-",app.resolve(jid,0)["url"])
        self.assertEqual(app.master_playlist(jid,0),links[0]["qualities"][0]["playlist"])
        self.assertIn("error",app.resolve(jid,1))
        old=app.JOBS[jid]["captured"]
        self.assertEqual(app.accept_bridge("100.1",dict(ready,captured=time.time()))[1],200)
        self.assertEqual(app.JOBS[jid]["captured"],old)
        self.assertEqual(app.accept_bridge("100.1",{"event":"finish"})[1],200)
        self.assertFalse(app.JOBS[jid]["running"])
        app.JOBS[jid]["captured"]-=101
        self.assertIn("error",app.resolve(jid,0))
    def test_job_timeout(self):
        app.accept_bridge("100.1",{"event":"begin"})
        jid=app.BRIDGE_RUNS["100.1"]
        app.JOBS[jid]["started"]-=331
        app.bridge_menu()
        self.assertFalse(app.JOBS[jid]["running"])

if __name__=="__main__": unittest.main()

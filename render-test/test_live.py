import os
import threading
import time
import unittest
from unittest.mock import patch

os.environ.update(MSX_TEST_TOKEN="fake-test-token-123456789", MSX_TEST_PIN="12345678",
                  MSX_TEST_EXPIRES_AT="9999999999", TINYFISH_API_KEY="fake")
import app

class TestLive(unittest.TestCase):
    def setUp(self):
        app.JOBS.clear()
        app.FAILURES.clear()
        app.CLIENT_READY = True
    def test_async_and_resolve(self):
        done = threading.Event()
        entered = threading.Event()
        def fake(**kwargs):
            entered.set()
            kwargs["on_capture"]([
                {"kind":"master", "url":"https://example.test/master.m3u8?temporary_token=x",
                 "seconds":888,"variants":3,"confirmed_variants":1},
            ])
            done.wait(2)
        jid = "A"*22
        with patch.object(app, "scrape_open_film", side_effect=fake) as capture:
            self.assertNotIn("prepare-", str(app.unlock("00000000")))
            self.assertIn("prepare-", str(app.unlock("12345678")))
            app.prepare(jid, head=True)
            self.assertEqual(len(app.JOBS), 0)
            app.prepare(jid)
            self.assertTrue(entered.wait(1))
            for _ in range(100):
                if app.JOBS[jid]["state"]=="ready": break
                time.sleep(.01)
            self.assertEqual(app.JOBS[jid]["state"], "ready")
            app.prepare(jid)
            app.prepare("B"*22)
            self.assertEqual(capture.call_count, 1)
            p=app.job_page(jid)
            self.assertNotIn("temporary_token", str(p))
            self.assertEqual(len(p["items"]),2)
            self.assertIn("video:resolve:", p["items"][0]["action"])
            self.assertEqual(app.resolve(jid,0)["url"], "https://example.test/master.m3u8?temporary_token=x")
            self.assertIn("error",app.resolve(jid,1))
            self.assertTrue(capture.call_args.kwargs["master_only"])
            app.JOBS[jid]["captured"] -= app.MAX_LINK_AGE+1
            self.assertIn("error",app.resolve(jid,0))
            done.set()
            for _ in range(100):
                if not app.JOBS[jid]["running"]: break
                time.sleep(.01)
            self.assertFalse(app.JOBS[jid]["running"])
    def test_variant_only_refused(self):
        jid = "V"*22
        def fake(**kwargs):
            kwargs["on_capture"]([{"kind":"film-length-vod","url":"https://example.test/v.m3u8","seconds":888}])
        with patch.object(app,"scrape_open_film",side_effect=fake):
            app.prepare(jid)
            for _ in range(100):
                if not app.JOBS[jid]["running"]: break
                time.sleep(.01)
            self.assertEqual(app.JOBS[jid]["state"],"failed")
            self.assertIn("error",app.resolve(jid,0))
    def test_missing_key(self):
        with patch.object(app,"KEY_READY",False):
            self.assertNotIn("prepare-",str(app.content()))
    def test_failure(self):
        jid="Z"*22
        with patch.object(app,"scrape_open_film",side_effect=RuntimeError("secret not logged")):
            app.prepare(jid)
            for _ in range(100):
                if not app.JOBS[jid]["running"]: break
                time.sleep(.01)
            self.assertEqual(app.JOBS[jid]["state"],"failed")

if __name__=="__main__":
    unittest.main()

"""MSX experiment: observe ordinary HLS playback of the CC BY 3.0 film Sintel.

Only the exact previously verified open-movie page is accepted. No browser API
key, CDP session URL, cookies, headers or signed HLS URL are written to logs.
The private CI artifact, if produced, is temporary and contains the observed
playlist URLs, not any media bytes. Success of capture is not playback success.
"""
from __future__ import annotations

import contextlib
import json
import math
import os
import re
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urljoin, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

API = "https://api.browser.tinyfish.ai"
FILM = "https://www.kinovod.xyz/film/315790-sintel"
COUNTRY = "KZ"
# Sintel runs ~15 minutes (including credits); exclude short ad playlists.
MIN_SECONDS = 720
MAX_SECONDS = 1050
MAX_MANIFEST = 1024 * 1024


class ProbeError(RuntimeError):
    pass


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


@dataclass(frozen=True)
class Manifest:
    url: str
    kind: str
    seconds: float
    variants: tuple[str, ...]


def parse_manifest(url: str, raw: bytes) -> Manifest | None:
    """Only ordinary unencrypted HLS, with VOD duration or master variants."""
    if len(raw) > MAX_MANIFEST or urlsplit(url).scheme != "https":
        return None
    try:
        lines = raw.decode("utf-8-sig").strip().splitlines()
    except UnicodeError:
        return None
    lines = [line.strip() for line in lines if line.strip()]
    if not lines or lines[0] != "#EXTM3U":
        return None
    if any(line.startswith("#EXT-X-SESSION-KEY:") or
           (line.startswith("#EXT-X-KEY:") and not re.search(r"(?:^|[:,])METHOD=NONE(?:,|$)", line))
           for line in lines):
        return None
    variants = []
    for i, line in enumerate(lines[:-1]):
        if line.startswith("#EXT-X-STREAM-INF:") and not lines[i + 1].startswith("#"):
            candidate = urljoin(url, lines[i + 1])
            if urlsplit(candidate).scheme == "https":
                variants.append(candidate)
    if variants:
        return Manifest(url, "master", 0, tuple(variants))
    seconds = 0.0
    try:
        for line in lines:
            if line.startswith("#EXTINF:"):
                value = float(line.split(":", 1)[1].split(",", 1)[0])
                if not math.isfinite(value) or value <= 0:
                    return None
                seconds += value
    except (ValueError, OverflowError):
        return None
    if "#EXT-X-ENDLIST" in lines and MIN_SECONDS <= seconds <= MAX_SECONDS:
        return Manifest(url, "film-length-vod", seconds, ())
    return None


def choose_playlists(manifests: dict[str, Manifest]) -> list[str]:
    media = {m.url for m in manifests.values() if m.kind == "film-length-vod"}
    masters = [m.url for m in manifests.values() if m.kind == "master" and media.intersection(m.variants)]
    # Prefer the actually observed master only when it links to a film-length VOD.
    return list(dict.fromkeys(masters + sorted(media)))


def api_request(key: str, method: str, path: str = "", data: dict | None = None):
    headers = {"X-API-Key": key, "Content-Type": "application/json"}
    req = Request(API + path, method=method, headers=headers,
                  data=json.dumps(data).encode() if data is not None else None)
    try:
        with build_opener(NoRedirect()).open(req, timeout=70 if method == "POST" else 20) as res:
            raw = res.read(128 * 1024 + 1)
            if len(raw) > 128 * 1024:
                raise ProbeError("Unexpected API response size")
            return res.status, json.loads(raw) if raw else {}
    except HTTPError as exc:
        raise ProbeError(f"TinyBrowser {method} HTTP {exc.code}") from None
    except (OSError, ValueError) as exc:
        raise ProbeError(f"TinyBrowser {method} {type(exc).__name__}") from None


@contextlib.contextmanager
def remote_browser(key: str):
    from playwright.sync_api import sync_playwright
    # A single session; idle limit also bounds leftover session if cleanup fails.
    status, data = api_request(key, "POST", data={"timeout_seconds": 120,
                                                "proxy_config": {"enabled": True, "country_code": COUNTRY}})
    sid = data.get("session_id", "")
    if status != 201 or not isinstance(sid, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", sid):
        raise ProbeError("Invalid TinyBrowser session response")
    try:
        cdp = data.get("cdp_url", "")
        endpoint = urlsplit(cdp)
        if (endpoint.scheme != "wss" or not endpoint.hostname or endpoint.username or endpoint.password
                or not any(endpoint.hostname == suffix or endpoint.hostname.endswith("." + suffix)
                           for suffix in ("tinyfish.ai", "tinyfish.io"))):
            raise ProbeError("Expected secure CDP WebSocket URL")
        with sync_playwright() as pw:
            browser = pw.chromium.connect_over_cdp(cdp, timeout=45000)
            try:
                if not browser.contexts:
                    raise ProbeError("Remote browser has no context")
                yield browser.contexts[0]
            finally:
                with contextlib.suppress(Exception):
                    browser.close()
    finally:
        # No retry of POST; at most two cleanup attempts of idempotent DELETE.
        for attempt in range(2):
            try:
                status, _ = api_request(key, "DELETE", "/" + sid)
                if status == 204:
                    print("SESSION_CLOSED", flush=True)
                    break
            except ProbeError:
                pass
            if attempt == 0:
                time.sleep(2)
        else:
            print("SESSION_CLEANUP_UNCONFIRMED (idle timeout configured)", flush=True)


def verify_country(page) -> None:
    response = page.goto("https://api.country.is/", wait_until="domcontentloaded", timeout=25000)
    if not response or not response.ok:
        raise ProbeError("Country service unavailable")
    data = json.loads(page.locator("body").inner_text(timeout=5000))
    country = data.get("country")
    print("COUNTRY=" + (country if isinstance(country, str) and re.fullmatch("[A-Z]{2}", country) else "UNKNOWN"), flush=True)
    if country != COUNTRY:
        raise ProbeError("Unexpected proxy country; no film requested")


def click_exact(frame, labels: tuple[str, ...]) -> bool:
    for label in labels:
        for locator in (frame.get_by_role("button", name=label, exact=True), frame.get_by_text(label, exact=True)):
            try:
                if locator.count() == 1 and locator.is_visible():
                    locator.click(timeout=2000)
                    return True
            except Exception:
                pass
    return False


def visible_text(page) -> str:
    texts = []
    for frame in page.frames:
        try:
            texts.append(frame.locator("body").inner_text(timeout=500)[:15000])
        except Exception:
            pass
    return "\n".join(texts)


def video_observation(page) -> tuple[float, bool]:
    longest_time, film_video = 0.0, False
    for frame in page.frames:
        try:
            items = frame.locator("video").evaluate_all("""vs => vs.map(v => ({
                duration: Number.isFinite(v.duration) ? v.duration : 0,
                time: v.currentTime, width: v.videoWidth, height: v.videoHeight
            }))""")
            for v in items:
                if MIN_SECONDS <= v.get("duration", 0) <= MAX_SECONDS:
                    film_video = film_video or bool(v.get("width") and v.get("height"))
                    longest_time = max(longest_time, float(v.get("time", 0)))
        except Exception:
            pass
    return longest_time, film_video


def scrape_open_film(url: str = FILM, *, max_wait: int = 170) -> dict:
    """One fixed, licensed film; API key from environment; no local fallback."""
    if url != FILM or not 1 <= max_wait <= 180:
        raise ProbeError("Only the fixed CC BY 3.0 film probe is enabled")
    key = os.environ.get("TINYFISH_API_KEY", "").strip()
    if not key:
        raise ProbeError("Missing TINYFISH_API_KEY")
    manifests: dict[str, Manifest] = {}
    pending = []
    result = {"country": COUNTRY, "title": "Sintel (2010)", "links": [], "capture_verified": False,
              "playback_seconds": 0.0, "film_video_dimensions": False, "player_error": None,
              "unconfirmed_candidates": [], "manifest_count": 0}
    with remote_browser(key) as ctx:
        page = ctx.pages[0] if ctx.pages else ctx.new_page()
        verify_country(page)
        # Listen before navigating to the film; keep reference to finished HLS requests.
        def finished(req):
            try:
                if len(pending) >= 80:
                    return
                response = req.response()
                if response and response.ok and (".m3u8" in urlsplit(req.url).path.lower() or
                    "mpegurl" in response.headers.get("content-type", "").lower()):
                    pending.append(response)
            except Exception:
                pass
        page.on("requestfinished", finished)
        response = page.goto(url, wait_until="domcontentloaded", timeout=30000)
        if not response or not response.ok or page.url.rstrip("/") != FILM:
            raise ProbeError("Film page unavailable or redirected")
        if not re.search(r"синтел|sintel", page.title(), re.I):
            raise ProbeError("Film identity not verified")
        start = time.monotonic()
        watch_clicked = audio_selected = play_clicked = False
        play_tries = 0
        while time.monotonic() - start < max_wait:
            # Process only already completed manifest responses, never download segments.
            while pending:
                response = pending.pop(0)
                try:
                    size = response.headers.get("content-length")
                    if size is not None and int(size) > MAX_MANIFEST:
                        continue
                    m = parse_manifest(response.url, response.body())
                    if m and len(manifests) < 80:
                        manifests[m.url] = m
                        print(f"MANIFEST kind={m.kind} seconds={m.seconds:.1f}", flush=True)
                except Exception:
                    pass
            txt = visible_text(page).lower()
            if "видео недоступно для просмотра в вашей стране" in txt:
                raise ProbeError("Geo restriction remains")
            if "captcha" in txt or "подтвердите, что вы не робот" in txt:
                raise ProbeError("Human verification required")
            if not watch_clicked:
                watch_clicked = click_exact(page.main_frame, ("СМОТРЕТЬ", "Смотреть"))
                if watch_clicked:
                    print("WATCH_CLICKED", flush=True)
            if not audio_selected:
                for frame in page.frames:
                    if click_exact(frame, ("Оригинал (ENG)", "Оригинал ENG", "Оригинал")):
                        audio_selected = True
                        print("ORIGINAL_AUDIO_SELECTED", flush=True)
                        break
            if not play_clicked and play_tries < 3:
                for frame in page.frames:
                    if click_exact(frame, ("Play", "Воспроизвести", "Play video")):
                        play_clicked = True
                        break
                    for selector in (".vjs-big-play-button", ".plyr__control--overlaid", ".jw-icon-playback", "button[aria-label='Play']", "video[controls]"):
                        try:
                            locator = frame.locator(selector)
                            if locator.count() == 1 and locator.is_visible():
                                locator.click(timeout=2000)
                                play_clicked = True
                                break
                        except Exception:
                            pass
                    if play_clicked:
                        break
                if play_clicked:
                    play_tries += 1
                    print("PLAY_CLICKED", flush=True)
            observed, frames = video_observation(page)
            result["playback_seconds"] = max(result["playback_seconds"], observed)
            result["film_video_dimensions"] = result["film_video_dimensions"] or frames
            result["links"] = choose_playlists(manifests)
            # A duration match is evidence, not proof of content; require affirmative
            # film-sized video element as well before releasing URLs to the MSX probe.
            result["capture_verified"] = bool(result["links"] and result["film_video_dimensions"])
            if "fragloadtimeout" in txt or "не удалось загрузить видео" in txt:
                result["player_error"] = "fragLoadTimeOut" if "fragloadtimeout" in txt else "player_load_error"
                break
            if result["capture_verified"] and result["playback_seconds"] >= 3:
                break
            page.wait_for_timeout(1000)
        if not result["capture_verified"]:
            # Do not publish an uncorroborated ad or other manifest as a film stream.
            result["unconfirmed_candidates"] = result["links"]
            result["links"] = []
        result["manifest_count"] = len(manifests)
    return result


def main() -> int:
    output = Path(os.environ.get("TINYBROWSER_PROBE_OUTPUT", "probe-result.json"))
    try:
        result = scrape_open_film()
    except Exception as exc:
        # Playwright exceptions may contain CDP URLs; log only safe errors/types.
        reason = str(exc) if isinstance(exc, ProbeError) else type(exc).__name__
        print("RESULT=FAILED " + reason, flush=True)
        output.write_text(json.dumps({"status": "failed", "reason": reason}), encoding="utf-8")
        return 2
    output.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
    report = {k: v for k, v in result.items() if k not in ("links", "unconfirmed_candidates")}
    report["candidate_count"] = len(result["unconfirmed_candidates"])
    report["captured_links"] = len(result["links"])
    print("RESULT=" + json.dumps(report, ensure_ascii=False), flush=True)
    return 0 if result["capture_verified"] else 2


if __name__ == "__main__":
    sys.exit(main())

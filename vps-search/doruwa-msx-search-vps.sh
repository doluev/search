#!/bin/bash
# Doruwa MSX search test 1.4.0-vps, upgrades only the dedicated temporary test.
# No GitHub Actions, Render, TinyFish, dependency installation or VPN changes.
set -euo pipefail
umask 022
ROOT=/opt/doruwa-sintel-vps-test
ACCOUNT=doruwa-sintel-test
HOMEDIR=/var/lib/doruwa-sintel-test
UNIT=doruwa-sintel-msx-test
CONF=/run/doruwa-sintel-msx-test.env
NGINX=/etc/nginx/conf.d/doruwa-sintel-test.conf
CERT=/etc/letsencrypt/live/48.102.12.23
[ "$(id -u)" -eq 0 ] || { echo "Run as root"; exit 1; }
[ -f "$ROOT/.doruwa-sintel-vps-test" ] && [ -x "$ROOT/venv/bin/python" ] || { echo "Previous Chromium test installation is missing"; exit 1; }
id "$ACCOUNT" >/dev/null
test -r "$CERT/fullchain.pem" && test -r "$CERT/privkey.pem" || { echo "Expected IP TLS certificate missing; no changes made"; exit 1; }
nginx -t
nft list chain inet vps_filter input >/dev/null
if [ -e "$NGINX" ]; then
    grep -Eq 'listen[[:space:]]+9444([[:space:]]|;)' "$NGINX" &&
    grep -q '127.0.0.1:18080' "$NGINX" || { echo "Unexpected existing test Nginx configuration; not overwriting"; exit 1; }
elif ss -H -ltn 'sport = :9444' | grep -q .; then
    echo "Port 9444 is already occupied; no changes made"
    exit 1
fi
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cat > "$STAGE/vps_probe.py" <<'DORUWA_VPS_PROBE_PY'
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
    entries: tuple[tuple[str, str], ...] = ()
    master_tags: tuple[str, ...] = ()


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
    entries = []
    for i, line in enumerate(lines[:-1]):
        if line.startswith("#EXT-X-STREAM-INF:") and not lines[i + 1].startswith("#"):
            candidate = urljoin(url, lines[i + 1])
            if urlsplit(candidate).scheme == "https":
                variants.append(candidate)
                entries.append((candidate, line))
    if variants:
        tags = tuple(line for line in lines if line.startswith(("#EXT-X-MEDIA:", "#EXT-X-VERSION:")) or line == "#EXT-X-INDEPENDENT-SEGMENTS")
        return Manifest(url, "master", 0, tuple(variants), tuple(entries), tags)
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


def _safe_manifest_url(url: str) -> bool:
    try:
        p = urlsplit(url)
        return (p.scheme == "https" and bool(p.hostname) and not p.username
                and not p.password and not p.fragment and (p.port is None or 1 <= p.port <= 65535))
    except (TypeError, ValueError):
        return False


def request_redirect_chain(request) -> tuple[str, ...]:
    """Observed Playwright request chain, oldest -> effective URL. Never log it."""
    urls = []
    while request is not None and len(urls) < 16:
        url = request.url
        if not _safe_manifest_url(url) or url in urls:
            return ()
        urls.append(url)
        request = request.redirected_from
    return tuple(reversed(urls)) if request is None else ()


def remember_redirects(redirects: dict[str, set[str]], chain: tuple[str, ...]):
    """Associate exact URL identities only within this capture; no token stripping."""
    if len(chain) < 2 or len(set(chain)) != len(chain) or not all(map(_safe_manifest_url, chain)):
        return
    for alias in chain[:-1]:
        redirects.setdefault(alias, set()).add(chain[-1])


def hls_attrs(line: str) -> dict[str, str]:
    """Parse HLS quoted values without splitting commas inside CODECS or names."""
    attrs = line.partition(":")[2]
    return {m.group(1): m.group(2).strip('"') for m in
            re.finditer(r'(?:^|,)([A-Z0-9-]+)=("[^"\r\n]*"|[^,\r\n]*)', attrs)}


def quality_master(master: Manifest, entry: str, vod: Manifest) -> dict | None:
    """A virtual Master with only the confirmed quality, retaining referenced rendition groups."""
    if not entry.startswith("#EXT-X-STREAM-INF:") or not _safe_manifest_url(vod.url):
        return None
    attrs = hls_attrs(entry)
    try:
        bandwidth = int(attrs.get("BANDWIDTH", "0"))
        if bandwidth <= 0:
            return None
    except ValueError:
        return None
    group_types = {"AUDIO", "VIDEO", "SUBTITLES", "CLOSED-CAPTIONS"}
    groups = {(k, attrs[k]) for k in group_types if k in attrs and attrs[k] != "NONE"}
    result = ["#EXTM3U"]
    found_groups = set()
    for tag in master.master_tags:
        if tag.startswith("#EXT-X-MEDIA:"):
            a = hls_attrs(tag); group = (a.get("TYPE"), a.get("GROUP-ID"))
            if group not in groups:
                continue
            if "URI" in a:
                uri = urljoin(master.url, a["URI"])
                if not _safe_manifest_url(uri) or '"' in uri:
                    return None
                tag = re.sub(r'(?<=,)URI="[^"]*"', lambda _: 'URI="'+uri+'"', tag, count=1)
                # URI is normally not first, but HLS permits arbitrary attribute order.
                tag = re.sub(r'(?<=:)URI="[^"]*"', lambda _: 'URI="'+uri+'"', tag, count=1)
            found_groups.add(group)
            result.append(tag)
        else:
            result.append(tag)
    if not groups.issubset(found_groups):
        return None
    resolution = attrs.get("RESOLUTION", "")
    match = re.fullmatch(r"(\d{1,5})x(\d{1,5})", resolution)
    height = int(match.group(2)) if match else 0
    codecs = attrs.get("CODECS", "")
    result += [entry, vod.url]
    playlist = "\n".join(result) + "\n"
    if len(playlist.encode()) > 32768:
        return None
    return {"playlist": playlist, "seconds": vod.seconds, "height": height,
            "bandwidth": bandwidth, "codecs": codecs}


def choose_master_candidates(manifests: dict[str, Manifest],
                             redirects: dict[str, set[str]] | None = None) -> list[dict]:
    """Only an observed master whose listed child resolves to a full, clear VOD."""
    redirects = redirects or {}
    candidates = []
    for master in manifests.values():
        if master.kind != "master" or not _safe_manifest_url(master.url):
            continue
        confirmed = []
        qualities = []
        for child, entry in dict.fromkeys(master.entries):
            if not _safe_manifest_url(child):
                continue
            targets = redirects.get(child, set())
            # An ambiguous alias cannot prove which effective playlist belongs to the master.
            if len(targets) > 1:
                continue
            effective = next(iter(targets), child)
            vod = manifests.get(effective)
            if vod and vod.kind == "film-length-vod" and MIN_SECONDS <= vod.seconds <= MAX_SECONDS:
                quality = quality_master(master, entry, vod)
                if quality is not None:
                    confirmed.append(vod)
                    qualities.append(quality)
        if confirmed:
            qualities.sort(key=lambda q: (q["height"], q["bandwidth"]), reverse=True)
            # Return the URL actually associated with the parsed master response.
            # Relative variant URIs were resolved against this effective URL.
            candidates.append({"url": master.url, "kind": "master",
                               "seconds": confirmed[0].seconds,
                               "variants": len(set(master.entries)),
                               "confirmed_variants": len(confirmed), "qualities": qualities})
    # Prefer the highest coverage of the advertised qualities, then count.
    return sorted(candidates, key=lambda x: (
        -x["confirmed_variants"] / x["variants"], -x["confirmed_variants"],
        -x["variants"], x["url"]))


def choose_playlists(manifests: dict[str, Manifest],
                     redirects: dict[str, set[str]] | None = None) -> list[str]:
    """Legacy diagnostic mode; delivery to MSX uses choose_master_candidates."""
    media = {m.url for m in manifests.values() if m.kind == "film-length-vod"}
    masters = [c["url"] for c in choose_master_candidates(manifests, redirects)]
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
def remote_browser(key: str, *, idle_seconds: int = 120):
    from playwright.sync_api import sync_playwright
    # A single session; idle limit also bounds leftover session if cleanup fails.
    status, data = api_request(key, "POST", data={"timeout_seconds": idle_seconds,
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


# Track actual advancement of the same, full-length decoded video, not merely a manifest.
class PlaybackProof:
    def __init__(self):
        self.previous = {}
        self.progress = {}

    def observe(self, states, now):
        current = {}
        for v in states:
            if not (MIN_SECONDS <= v.get("duration", 0) <= MAX_SECONDS and v.get("width", 0) > 0
                    and v.get("height", 0) > 0 and not v.get("paused", True)
                    and v.get("ready", 0) >= 2 and not v.get("error") and not v.get("seeking")):
                continue
            key = (v.get("frame"), v.get("element"))
            value = float(v.get("time", 0))
            old = self.previous.get(key)
            if old:
                elapsed = now - old[1]
                delta = value - old[0]
                # Reject seeks, time jumps and non-progressing samples.
                if 0 < elapsed <= 12 and 0 < delta <= elapsed * 1.5 + 0.3:
                    self.progress[key] = self.progress.get(key, 0) + delta
                else:
                    self.progress[key] = 0
            else:
                self.progress[key] = 0
            current[key] = (value, now)
        self.previous = current
        self.progress = {k: v for k, v in self.progress.items() if k in current}
        return max(self.progress.values(), default=0.0)


def video_observation(page, diagnostics=None) -> tuple[float, bool, list]:
    longest_time, film_video, states = 0.0, False, []
    for frame in page.frames:
        location = urlsplit(frame.url)
        frame_info = {"host": location.hostname or "inline", "top": frame == page.main_frame,
                      "browser_error": location.scheme == "chrome-error"}
        try:
            items = frame.locator("video").evaluate_all("""vs => {
                // WeakMap keeps identity across observations but never exposes the video URL.
                const key = '__doruwaVideoProbeIds';
                if (!window[key]) window[key] = {map:new WeakMap(),next:0};
                const ids = window[key];
                return vs.map(v => {
                    if (!ids.map.has(v)) ids.map.set(v,++ids.next);
                    return {element:ids.map.get(v), duration:Number.isFinite(v.duration)?v.duration:0,
                        time:v.currentTime, width:v.videoWidth, height:v.videoHeight, paused:v.paused,
                        seeking:v.seeking, ready:v.readyState, network:v.networkState,
                        error:v.error?v.error.code:null, source:v.srcObject?'stream':v.currentSrc.startsWith('blob:')?'blob':v.currentSrc?'url':'none'};
                });
            }""")
            for v in items[:8]:
                v["frame"] = id(frame)
            frame_info["videos"] = len(items)
            states.extend(items[:8])
            for v in items:
                if MIN_SECONDS <= v.get("duration", 0) <= MAX_SECONDS:
                    film_video = film_video or bool(v.get("width") and v.get("height"))
                    longest_time = max(longest_time, float(v.get("time", 0)))
        except Exception as exc:
            frame_info["error"] = type(exc).__name__
        if diagnostics is not None and len(diagnostics) < 16:
            diagnostics.append(frame_info)
    return longest_time, film_video, states[:12]


def failed_child_frames(diagnostics):
    """Only fail early when *all* observed child frames are browser error documents."""
    children = [frame for frame in diagnostics if not frame.get("top", False)]
    return bool(children) and all(f.get("browser_error") for f in children)


@contextlib.contextmanager
def local_chrome_context():
    """Fresh system Chromium profile for an explicit VPS diagnostic."""
    from playwright.sync_api import sync_playwright
    with sync_playwright() as pw:
        browser = pw.chromium.launch(executable_path="/usr/bin/chromium", headless=True, chromium_sandbox=True)
        try:
            context = browser.new_context(accept_downloads=False)
            yield context
        finally:
            browser.close()


def scrape_open_film(url: str = FILM, *, max_wait: int = 170, on_capture=None, hold_seconds: int = 0, on_progress=None, on_manifest=None, master_only: bool = False, require_playback: bool = False, local_chrome: bool = False, vps_delivery: bool = False) -> dict:
    """One fixed, licensed film; API key from environment; no local fallback."""
    if url != FILM or not 1 <= max_wait <= 180 or not 0 <= hold_seconds <= 180:
        raise ProbeError("Only the fixed CC BY 3.0 film probe is enabled")
    key = os.environ.get("TINYFISH_API_KEY", "").strip()
    if vps_delivery and (not local_chrome or on_capture is None):
        raise ProbeError("Direct delivery requires a local browser and callback")
    if local_chrome and not vps_delivery and (not require_playback or on_capture is not None or on_manifest is not None or hold_seconds):
        raise ProbeError("Local Chrome is diagnostic only")
    if not key and not local_chrome:
        raise ProbeError("Missing TINYFISH_API_KEY")
    manifests: dict[str, Manifest] = {}
    redirects: dict[str, set[str]] = {}
    pending = []
    network_events = []
    result = {"country": None if local_chrome else COUNTRY, "title": "Sintel (2010)", "links": [], "capture_verified": False, "master_verified": False,
              "playback_seconds": 0.0, "film_video_dimensions": False, "player_error": None,
              "unconfirmed_candidates": [], "manifest_count": 0, "network_events": [],
              "variant_probe": None, "final_video_states": [], "verified_advancement": 0.0, "playback_verified": False}
    def progress(stage):
        if on_progress:
            on_progress(stage)
    proof = PlaybackProof()
    progress("session_start")
    manager = local_chrome_context() if local_chrome else remote_browser(key, idle_seconds=max(120, hold_seconds + 120))
    with manager as ctx:
        page = ctx.pages[0] if ctx.pages else ctx.new_page()
        if not local_chrome:
            progress("country_check")
            verify_country(page)
        progress("film_loading")
        # Collect only redacted HLS/media outcomes, without cookies, URLs, query strings.
        if require_playback:
            # Native events survive short-lived video elements which polling could miss.
            event_names = {"loadstart", "loadedmetadata", "loadeddata", "playing", "waiting",
                           "stalled", "emptied", "error", "abort", "pause"}
            ctx.add_init_script("""(() => {
                for (const kind of ['loadstart','loadedmetadata','loadeddata','playing','waiting','stalled','emptied','error','abort','pause']) {
                    document.addEventListener(kind, e => {
                        const v=e.target;
                        if (!(v instanceof HTMLVideoElement)) return;
                        console.debug('DORUWA_VIDEO_EVENT '+JSON.stringify({kind,
                            duration:Number.isFinite(v.duration)?v.duration:0,time:v.currentTime,
                            width:v.videoWidth,height:v.videoHeight,ready:v.readyState,
                            network:v.networkState,error:v.error?v.error.code:0}));
                    }, true);
                }
            })()""")
            recorded_events = []
            def native_console(msg):
                try:
                    prefix = "DORUWA_VIDEO_EVENT "
                    if len(recorded_events) >= 40 or not msg.text.startswith(prefix) or len(msg.text) > 400:
                        return
                    data = json.loads(msg.text[len(prefix):])
                    if data.get("kind") not in event_names:
                        return
                    clean = {"kind":data["kind"]}
                    for field in ("duration","time","width","height","ready","network","error"):
                        val = data.get(field)
                        if type(val) in (int,float) and math.isfinite(val) and 0<=val<=100000:
                            clean[field] = val
                    recorded_events.append(clean)
                    print("NATIVE_EVENT " + json.dumps(clean),flush=True)
                except Exception:
                    pass
            page.on("console",native_console)
        def kind(req):
            path = urlsplit(req.url).path.lower()
            if ".m3u8" in req.url.lower():
                return "manifest"
            if path.endswith((".ts", ".m4s", ".mp4", ".aac", ".webm")) or req.resource_type == "media":
                return "media"
            return None

        def net_event(req, status):
            k = kind(req)
            if not k or len(network_events) >= 60:
                return
            item = {"kind": k, "host": urlsplit(req.url).hostname, "status": status}
            network_events.append(item)
            print("NETWORK " + json.dumps(item), flush=True)

        # Only log fixed categories, never full browser messages or signed URLs.
        warnings_seen = set()
        def classify_warning(message):
            for token in ("content security policy", "x-frame-options", "frame-ancestors",
                          "cors policy", "mixed content", "notallowederror", "notsupportederror",
                          "media_err", "decode error", "fragloaderror", "manifestloaderror",
                          "err_blocked_by_response", "err_blocked_by_client", "err_timed_out",
                          "err_name_not_resolved", "err_connection_reset", "err_tunnel_connection_failed"):
                if token in message.lower() and token not in warnings_seen:
                    warnings_seen.add(token)
                    print("BROWSER_WARNING " + token, flush=True)
        if require_playback:
            page.on("console", lambda msg: classify_warning(msg.text) if msg.type in ("warning","error") else None)
            page.on("pageerror", lambda exc: classify_warning(str(exc)))
            with contextlib.suppress(Exception):
                caps = page.evaluate("""() => ({
                  mse: typeof MediaSource !== 'undefined',
                  avc: typeof MediaSource !== 'undefined' && MediaSource.isTypeSupported('video/mp4; codecs="avc1.42E01E"'),
                  aac: typeof MediaSource !== 'undefined' && MediaSource.isTypeSupported('audio/mp4; codecs="mp4a.40.2"'),
                  nativeHls: !!document.createElement('video').canPlayType('application/vnd.apple.mpegurl')
                })""")
                print("MEDIA_SUPPORT " + json.dumps(caps),flush=True)
        document_events = 0
        def document_event(req, status):
            nonlocal document_events
            if (req.resource_type == "document" or
                (req.resource_type in ("script","xhr","fetch") and
                 (isinstance(status,str) or status >= 400))) and document_events < 40:
                document_events += 1
                print("DOCUMENT_NETWORK " + json.dumps({"host":urlsplit(req.url).hostname or "inline",
                    "type":req.resource_type,"status":status}),flush=True)

        def failed(req):
            failure = req.failure or "FAILED"
            status = failure if re.fullmatch(r"(?:net::)?ERR_[A-Z0-9_]+", failure) else "FAILED"
            net_event(req, status)
            document_event(req, status)

        def response_seen(response):
            net_event(response.request, response.status)
            document_event(response.request, response.status)
            if kind(response.request) == "media" and len(network_events) < 60:
                headers = response.headers
                print("MEDIA_HEADERS " + json.dumps({"status": response.status,
                    "mime": headers.get("content-type", "").split(";")[0][:100],
                    "range": bool(headers.get("content-range"))}), flush=True)

        page.on("requestfailed", failed)
        page.on("response", response_seen)
        # Listen before navigating to the film; keep reference to finished HLS requests.
        def finished(req):
            try:
                if len(pending) >= 80:
                    return
                response = req.response()
                if response and response.ok and (".m3u8" in req.url.lower() or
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
        progress("film_loaded")
        start = time.monotonic()
        watch_clicked = audio_selected = False
        play_tries = 0
        last_play = -100.0
        last_snapshot = -100.0
        frame_error_since = None
        variant_probed: set[str] = set()
        master_candidates = []
        while time.monotonic() - start < max_wait:
            # Process only already completed manifest responses, never download segments.
            while pending:
                response = pending.pop(0)
                try:
                    size = response.headers.get("content-length")
                    if size is not None and int(size) > MAX_MANIFEST:
                        continue
                    raw = response.body()
                    m = parse_manifest(response.url, raw)
                    if m and len(manifests) < 80:
                        manifests[m.url] = m
                        chain = request_redirect_chain(response.request)
                        if chain and chain[-1] == m.url:
                            remember_redirects(redirects, chain)
                        if len(chain) > 1:
                            print(f"MANIFEST_REDIRECT kind={m.kind} hops={len(chain)-1}", flush=True)
                        if on_manifest:
                            on_manifest(m, raw)
                        print(f"MANIFEST kind={m.kind} seconds={m.seconds:.1f} variants={len(m.variants)} host={urlsplit(m.url).hostname}", flush=True)
                        # One normal, CORS-respecting browser request for metadata of a
                        # listed master variant. No fragment/media download, no URL guessing.
                        if (local_chrome or not require_playback or on_capture is not None) and m.kind == "master" and m.url not in variant_probed and len(variant_probed) < 3 and m.variants:
                            variant_probed.add(m.url)
                            try:
                                variants = list(dict.fromkeys(m.variants))[:4] if master_only else list(m.variants)[:1]
                                frame = response.request.frame
                                infos = frame.evaluate("""async (urls) => Promise.all(urls.map(async (url) => {
                                  const c = new AbortController();
                                  const timeout = setTimeout(() => c.abort(), 15000);
                                  try {
                                    const r = await fetch(url, {signal:c.signal, credentials:'same-origin', redirect:'follow'});
                                    if (!r.ok) return {status:r.status};
                                    const mime=(r.headers.get('content-type')||'').toLowerCase();
                                    const path=new URL(r.url).pathname.toLowerCase();
                                    if (!mime.includes('mpegurl') && !path.includes('.m3u8')) {
                                      if (r.body) await r.body.cancel();
                                      return {status:r.status, notManifest:true};
                                    }
                                    const reader = r.body.getReader(); let total = 0, chunks = [];
                                    while (true) {
                                      const {done,value} = await reader.read(); if(done) break;
                                      total += value.length;
                                      if(total > 1048576) { await reader.cancel(); return {status:r.status,tooLarge:true}; }
                                      chunks.push(value);
                                    }
                                    const bytes = new Uint8Array(total); let offset=0;
                                    for(const chunk of chunks){bytes.set(chunk,offset);offset+=chunk.length;}
                                    return {status:r.status, url:r.url, text:new TextDecoder().decode(bytes)};
                                  } catch(e) { return {error:e.name}; }
                                  finally {clearTimeout(timeout);}
                                }))""", variants)
                                for variant, info in zip(variants, infos):
                                    result["variant_probe"] = {k:v for k,v in info.items() if k not in ("text", "url")}
                                    effective = info.get("url", variant)
                                    child = parse_manifest(effective, info.get("text", "").encode()) if _safe_manifest_url(effective) else None
                                    if child:
                                        manifests[child.url] = child
                                        remember_redirects(redirects, (variant, child.url))
                                        if on_manifest:
                                            on_manifest(child, info.get("text", "").encode())
                                        result["variant_probe"]["kind"] = child.kind
                                        result["variant_probe"]["seconds"] = child.seconds
                                    print("VARIANT_PROBE " + json.dumps(result["variant_probe"]), flush=True)
                            except Exception as exc:
                                result["variant_probe"] = {"error": type(exc).__name__}
                                print("VARIANT_PROBE " + json.dumps(result["variant_probe"]), flush=True)
                    elif raw.lstrip().startswith(b"#EXTM3U"):
                        # Count duration for diagnostic distinction from short ads, without publishing the URL.
                        durations = re.findall(rb"(?m)^#EXTINF:([0-9.]+)", raw)
                        seconds = sum(float(v) for v in durations[:10000])
                        print(f"MANIFEST_UNCLASSIFIED seconds={seconds:.1f} segments={len(durations)} host={urlsplit(response.url).hostname}", flush=True)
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
                    progress("watch_clicked")
            if not audio_selected:
                for frame in page.frames:
                    if click_exact(frame, ("Оригинал (ENG)", "Оригинал ENG", "Оригинал")):
                        audio_selected = True
                        print("ORIGINAL_AUDIO_SELECTED", flush=True)
                        progress("audio_selected")
                        break
            elapsed = time.monotonic() - start
            frame_diagnostics = []
            observed, frames, states = video_observation(page, frame_diagnostics)
            advancement = proof.observe(states, time.monotonic())
            result["verified_advancement"] = max(result["verified_advancement"], advancement)
            result["playback_verified"] = result["verified_advancement"] >= 3
            if elapsed - last_snapshot >= (8 if require_playback else 25):
                last_snapshot = elapsed
                known_ui = [word for word in ("восстанавливаем соединение", "не удалось загрузить видео", "fragloadtimeout", "реклама", "пропустить", "оригинал", "войти", "авторизация", "смотреть") if word in txt]
                print("PLAYER_STATE " + json.dumps({"elapsed":round(elapsed), "ui":known_ui, "video":states,"frames":frame_diagnostics,"pages":len(ctx.pages),"advancement":round(advancement,2)}, ensure_ascii=False), flush=True)
            if play_tries < 3 and elapsed - last_play >= (12 if play_tries else 3) and not any(not v.get("paused", True) for v in states):
                last_play = elapsed
                play_clicked = False
                for frame in page.frames:
                    if click_exact(frame, ("Play", "Воспроизвести", "Play video")):
                        play_clicked = True
                        break
                    for selector in (".vjs-big-play-button", ".plyr__control--overlaid", ".jw-icon-playback[aria-label='Play']", "button[aria-label='Play']", "video[controls]"):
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
                    progress("play_clicked")
            result["final_video_states"] = states
            result["playback_seconds"] = max(result["playback_seconds"], observed)
            result["film_video_dimensions"] = result["film_video_dimensions"] or frames
            master_candidates = choose_master_candidates(manifests, redirects)
            result["master_verified"] = bool(master_candidates)
            result["capture_verified"] = bool(master_candidates and result["film_video_dimensions"])
            result["links"] = ([master_candidates[0]["url"]] if master_candidates else []) if master_only else choose_playlists(manifests, redirects)
            if on_capture and result["links"] and (not require_playback or result["playback_verified"]):
                if master_only:
                    selected = master_candidates[0]
                    print("MASTER_VERIFIED " + json.dumps({k:v for k,v in selected.items() if k not in ("url", "qualities")}), flush=True)
                    on_capture([selected])
                else:
                    # Legacy diagnostics retain media playlist metadata.
                    on_capture([{"url": u, "kind": manifests[u].kind,
                                 "seconds": manifests[u].seconds, "variants": len(manifests[u].variants)}
                                for u in result["links"]])
                if hold_seconds:
                    # Monitor native playback without fetching or relaying media bytes.
                    hold_start = time.monotonic()
                    deadline = hold_start + hold_seconds
                    while time.monotonic() < deadline:
                        elapsed_hold = time.monotonic() - hold_start
                        video_time, dimensions, hold_states = video_observation(page)
                        media_statuses = {}
                        for event in network_events:
                            if event["kind"] == "media":
                                status = str(event["status"])
                                media_statuses[status] = media_statuses.get(status, 0) + 1
                        print("HOLD_STATE " + json.dumps({"elapsed": round(elapsed_hold),
                            "film_time": round(video_time, 2), "has_dimensions": dimensions,
                            "video": hold_states, "media_statuses": media_statuses}), flush=True)
                        wait = min(10, max(0, deadline - time.monotonic()))
                        if wait:
                            page.wait_for_timeout(int(wait * 1000))
                break
            # A duration match is evidence, not proof of content; require affirmative
            # film-sized video element as well before releasing URLs to the MSX probe.
            result["capture_verified"] = bool(result["links"] and result["film_video_dimensions"])
            if require_playback and watch_clicked and not manifests and failed_child_frames(frame_diagnostics):
                if frame_error_since is None:
                    frame_error_since = time.monotonic()
                elif time.monotonic() - frame_error_since >= 20:
                    result["player_error"] = "embedded_browser_document_error"
                    print("EARLY_STOP embedded_browser_document_error",flush=True)
                    break
            else:
                frame_error_since = None
            if "fragloadtimeout" in txt or "не удалось загрузить видео" in txt:
                result["player_error"] = "fragLoadTimeOut" if "fragloadtimeout" in txt else "player_load_error"
                break
            if result["capture_verified"] and (result["playback_verified"] if require_playback else result["playback_seconds"] >= 3):
                break
            page.wait_for_timeout(1000)
        if (require_playback and not result["playback_verified"]) or (not result["capture_verified"] and not (master_only and result["master_verified"])):
            # Do not publish an uncorroborated ad or other manifest as a film stream.
            result["unconfirmed_candidates"] = result["links"]
            result["links"] = []
        if local_chrome:
            result["qualities"] = [
                {"height": q["height"], "bandwidth": q["bandwidth"]}
                for q in (master_candidates[0]["qualities"] if master_candidates else [])
            ]
            result["links"] = []
            result["unconfirmed_candidates"] = []
        result["manifest_count"] = len(manifests)
        result["network_events"] = network_events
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
    report = {k: v for k, v in result.items() if k not in ("links", "unconfirmed_candidates", "network_events")}
    report["candidate_count"] = len(result["unconfirmed_candidates"])
    report["captured_links"] = len(result["links"])
    print("RESULT=" + json.dumps(report, ensure_ascii=False), flush=True)
    return 0 if result["capture_verified"] else 2


if __name__ == "__main__":
    sys.exit(main())
DORUWA_VPS_PROBE_PY
cat > "$STAGE/catalog.py" <<'DORUWA_CATALOG_PY'
"""Read-only title discovery. Playback eligibility is separate from site metadata."""
from __future__ import annotations
from dataclasses import dataclass, field
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import urljoin, urlsplit, urlencode
from urllib.request import build_opener, HTTPRedirectHandler, Request
import json
import re
import threading
import time
import secrets
import unicodedata

SITE = "https://www.kinovod.xyz"
SINTEL_PATH = "/film/315790-sintel"
MAX_HTML = 2 * 1024 * 1024
HOSTS = {"www.kinovod.xyz", "kinovod.xyz"}
LIBRARY_PATH = Path(__file__).with_name("catalog.json")

def norm(value):
    return " ".join(unicodedata.normalize("NFKC", value).casefold().replace("ё","е").split())

def clean(value, size=120):
    return re.sub(r"\s+", " ", str(value or "")).strip()[:size].replace("{","(").replace("}",")")

def https_url(value):
    if not isinstance(value, str) or not 1 <= len(value) <= 8192:
        return None
    if any(ord(c)<33 or ord(c)==127 for c in value) or any(c in value for c in '\\<>"'):
        return None
    try:
        p = urlsplit(value)
        if p.scheme != "https" or not p.hostname or p.username or p.password or p.fragment:
            return None
        if p.port not in (None,443) and not 1 <= p.port <= 65535:
            return None
        return value
    except ValueError:
        return None

def site_url(value):
    u = https_url(value)
    if not u:
        return None
    p = urlsplit(u)
    return u if p.hostname in HOSTS and p.port in (None,443) else None

def film_url(href):
    if not isinstance(href,str):
        return None
    u=site_url(urljoin(SITE+"/",href))
    if not u:
        return None
    p=urlsplit(u)
    if not re.fullmatch(r"/film/\d+-[\w-]+/?",p.path) or p.query:
        return None
    return SITE+p.path.rstrip("/")

@dataclass
class Movie:
    title: str
    year: str = ""
    info: str = ""
    poster: str = ""
    page: str = ""
    source: str = "metadata"
    streams: tuple = ()
    aliases: tuple = ()

    @property
    def playable(self):
        return self.source == "sintel" or bool(self.streams)

BUILTINS = (
    Movie("Синтел","2010","Открытый фильм",page=SITE+SINTEL_PATH,source="sintel",aliases=("Sintel",)),
    Movie("Большой Бак Банни","2008","Контрольный HLS",source="demo",
          streams=(("Авто","https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8"),),
          aliases=("Big Buck Bunny","Большой заяц Баки","Бак Банни")),
)

class Cards(HTMLParser):
    """Parse the site's li.item/.title a metadata; never inspect a player."""
    VOID = {"area","base","br","col","embed","hr","img","input","link","meta","param","source","track","wbr"}
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.stack=[]
        self.current=None
        self.depth=None
        self.items=[]
        self.seen=set()
    def has(self,cl):
        return any(cl in classes for _,classes in self.stack)
    def handle_starttag(self,tag,attrs):
        attrs=dict(attrs);classes=set((attrs.get("class") or "").split())
        if tag=="li" and "item" in classes and self.current is None:
            self.current={"title":[],"year":[],"quality":[],"rating":[]}
            self.depth=len(self.stack)
        if tag not in self.VOID:
            self.stack.append((tag,classes))
        if self.current is None:
            return
        if tag=="a" and self.has("title"):
            href=film_url(attrs.get("href"))
            if href and not self.current.get("page"):
                self.current["page"]=href
        if tag=="img" and self.has("poster"):
            for k in ("data-src","src"):
                src=attrs.get(k)
                if src:
                    url=https_url(urljoin(SITE+"/",src))
                    if url:
                        self.current["poster"]=url;break
    def handle_startendtag(self,tag,attrs):
        self.handle_starttag(tag,attrs)
        if tag not in self.VOID:
            self.handle_endtag(tag)
    def handle_data(self,data):
        if self.current is None or any(t in ("script","style") for t,_ in self.stack):
            return
        for key in ("title","year","quality","rating"):
            if self.has(key) or key=="quality" and self.has("q"):
                if sum(len(x) for x in self.current[key])<300:
                    self.current[key].append(data)
                break
    def handle_endtag(self,tag):
        idx=next((i for i in range(len(self.stack)-1,-1,-1) if self.stack[i][0]==tag),None)
        if idx is None:
            return
        if self.current is not None and idx<=self.depth:
            d=self.current;self.current=None;self.depth=None
            title=clean("".join(d["title"]))
            page=d.get("page")
            if title and page and page not in self.seen and len(self.items)<40:
                self.seen.add(page)
                source="sintel" if page==SITE+SINTEL_PATH else "metadata"
                year=clean("".join(d["year"]),12)
                info=" · ".join(filter(None,[clean("".join(d["quality"]),25),clean("".join(d["rating"]),20)]))
                self.items.append(Movie(title,year,info,d.get("poster",""),page,source))
        del self.stack[idx:]

class SameSiteRedirect(HTTPRedirectHandler):
    max_redirections=3
    max_repeats=1
    def redirect_request(self,req,fp,code,msg,headers,newurl):
        if not site_url(newurl):
            raise ValueError("Unexpected search redirect")
        return super().redirect_request(req,fp,code,msg,headers,newurl)

def remote_search(query):
    url=SITE+"/search?"+urlencode({"query":query})
    req=Request(url,headers={"User-Agent":"Mozilla/5.0","Accept":"text/html"})
    with build_opener(SameSiteRedirect()).open(req,timeout=8) as response:
        if not site_url(response.geturl()):
            raise ValueError("Unexpected search source")
        if "html" not in response.headers.get("Content-Type","").lower():
            raise ValueError("Unexpected search content")
        raw=response.read(MAX_HTML+1)
        if len(raw)>MAX_HTML:
            raise ValueError("Search response too large")
        parser=Cards();parser.feed(raw.decode(response.headers.get_content_charset() or "utf-8",errors="replace"));parser.close()
        return parser.items

def local_library(path=LIBRARY_PATH):
    result=list(BUILTINS)
    try:
        if not path.is_file() or path.stat().st_size>256*1024:
            return result
        data=json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(data,list):
            return result
        for row in data[:100]:
            if not isinstance(row,dict):
                continue
            title=clean(row.get("title"))
            if not title:
                continue
            streams=[]
            raw=row.get("qualities")
            if isinstance(raw,list):
                for q in raw[:8]:
                    if isinstance(q,dict):
                        u=https_url(q.get("hls"));l=clean(q.get("label"),35)
                        if u and l and ".m3u8" in urlsplit(u).path.lower():
                            streams.append((l,u))
            else:
                u=https_url(row.get("hls"))
                if u and ".m3u8" in urlsplit(u).path.lower():
                    streams.append(("Авто",u))
            if not streams:
                continue
            aliases=row.get("aliases",[])
            result.append(Movie(title,clean(row.get("year"),12),"Личный каталог",
                https_url(row.get("poster")) or "",source="library",streams=tuple(streams),
                aliases=tuple(clean(x) for x in aliases[:10] if isinstance(x,str)) if isinstance(aliases,list) else ()))
    except (OSError,ValueError,TypeError):
        print("CATALOG_LOCAL_INVALID",flush=True)
    return result

LOCK=threading.RLock()
NETWORK_LOCK=threading.Lock()
MOVIES={}
SEARCH_CACHE={}

def register(movie):
    with LOCK:
        now=time.monotonic()
        for key,(when,_) in list(MOVIES.items()):
            if now-when>900:
                del MOVIES[key]
        matching=next((key for key,(_,old) in MOVIES.items() if old==movie),None)
        if matching:
            MOVIES[matching]=(now,movie);return matching
        while len(MOVIES)>=128:
            del MOVIES[next(iter(MOVIES))]
        key=secrets.token_urlsafe(16)
        MOVIES[key]=(now,movie)
        return key

def lookup(key):
    with LOCK:
        entry=MOVIES.get(key)
        return entry[1] if entry and time.monotonic()-entry[0]<=900 else None

def search(query):
    query=clean(query,80)
    if len(query)<2:
        return [],"Введите хотя бы два символа."
    local=[m for m in local_library() if any(norm(query) in norm(x) for x in (m.title,*m.aliases))]
    # Do not let repeated requests from the on-screen keyboard open many connections.
    cache_key=norm(query)
    note=""
    with LOCK:
        cached=SEARCH_CACHE.get(cache_key)
    if cached and time.monotonic()-cached[0]<90:
        remote=cached[1]
    elif NETWORK_LOCK.acquire(blocking=False):
        try:
            remote=remote_search(query)
            with LOCK:
                while len(SEARCH_CACHE)>=32:
                    del SEARCH_CACHE[next(iter(SEARCH_CACHE))]
                SEARCH_CACHE[cache_key]=(time.monotonic(),remote)
        except Exception as exc:
            remote=[]
            note="Поиск Киновода временно недоступен."
            print("CATALOG_SEARCH_ERROR "+type(exc).__name__,flush=True)
        finally:
            NETWORK_LOCK.release()
    else:
        remote=[]
        note="Поиск занят, попробуйте ещё раз."
    # Prefer immediately usable local entries and deduplicate matching titles.
    combined=[]
    for movie in local+remote:
        duplicate=next((i for i,x in enumerate(combined) if
                        (movie.page and x.page==movie.page) or
                        (norm(movie.title)==norm(x.title) and (movie.year==x.year or not movie.year or not x.year))),None)
        if duplicate is None:
            combined.append(movie)
        elif movie.poster and not combined[duplicate].poster:
            old=combined[duplicate]
            combined[duplicate]=Movie(old.title,old.year or movie.year,old.info or movie.info,movie.poster,
                 old.page or movie.page,old.source,old.streams,old.aliases)
    return combined[:10],note
DORUWA_CATALOG_PY
cat > "$STAGE/msx_app.py" <<'DORUWA_MSX_APP_PY'
"""PIN-gated MSX search and licensed HLS test; no media proxy."""
import hmac
import math
import importlib.util
from importlib.metadata import version
import sys
import json
import os
import re
import secrets
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit, urljoin

import catalog
from vps_probe import scrape_open_film, parse_manifest, hls_attrs, _safe_manifest_url

TOKEN = os.environ.get("MSX_TEST_TOKEN", "")
PIN = os.environ.get("MSX_TEST_PIN", "")
BASE = os.environ.get("RENDER_EXTERNAL_URL", "http://127.0.0.1:10000").rstrip("/")
EXPIRY = int(os.environ.get("MSX_TEST_EXPIRES_AT", "0"))
if len(TOKEN) < 20 or not EXPIRY:
    raise SystemExit("Missing test access configuration")
PIN_ENABLED = len(PIN) == 8 and PIN.isascii() and PIN.isdigit()
KEY_READY = True
CLIENT_READY = importlib.util.find_spec("playwright") is not None
VERSION = "1.4.0-vps"
CONTROL_HLS = "https://demo-public.gvideo.io/videos/2675_w6nGXEimHz4Z6t1j/master.m3u8"
CONTROL_BUNNY = "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8"
PIN_LOCK, JOB_LOCK = threading.Lock(), threading.RLock()
FAILURES, JOBS = [], {}
BRIDGE_RUNS = {}
RUN_LIMIT = 1
HOLD_SECONDS = 65
MAX_LINK_AGE = 100
MAX_CAPTURE_WAIT = 90
STAGES = {
    "session_start": "Запускаем Chromium на VPS",
    "country_check": "Проверяем сеть VPS",
    "film_loading": "Открываем страницу фильма",
    "film_loaded": "Страница загружена",
    "watch_clicked": "Нажали Смотреть; ждём плеер",
    "play_clicked": "Нажали Play в плеере; ждём HLS",
    "audio_selected": "Выбрана оригинальная озвучка",
}

def valid_hls(raw):
    p = urlsplit(raw)
    if p.scheme != "https" or not p.hostname or p.username or p.password or ".m3u8" not in p.path.lower() or any(ord(c) < 32 for c in raw):
        raise ValueError("Invalid HLS URL")
    return raw

def tv_index(base, raw, duration):
    if not isinstance(raw,str) or len(raw.encode())>524288:
        raise ValueError("Invalid index")
    vod = parse_manifest(base,raw.encode())
    if not vod or vod.kind!="film-length-vod" or abs(vod.seconds-duration)>0.1:
        raise ValueError("Invalid duration")
    def absolute(uri):
        u=urljoin(base,uri)
        if not _safe_manifest_url(u) or any(ord(c)<33 or c=='"' for c in u):
            raise ValueError("Invalid media URI")
        return u
    lines=[]
    count=0
    for line in raw.strip().splitlines():
        line=line.strip()
        if not line:
            continue
        if not line.startswith("#"):
            line=absolute(line)
            count+=1
        elif "URI=" in line:
            if not line.startswith("#EXT-X-MAP:") or not re.search(r'URI="[^"]+"',line):
                raise ValueError("Unsupported URI tag")
            line=re.sub(r'URI="([^"]+)"',lambda m:'URI="'+absolute(m[1])+'"',line)
        lines.append(line)
    if not count or count!=sum(l.startswith("#EXTINF:") for l in lines):
        raise ValueError("Invalid segment count")
    return "\n".join(lines)+"\n"


def validated_master(candidates):
    """Fail closed: exactly one verified Master; never a Variant or segment."""
    if not isinstance(candidates, list) or len(candidates) != 1:
        raise ValueError("Expected one master")
    c = candidates[0]
    if not isinstance(c, dict) or c.get("kind") != "master":
        raise ValueError("Missing master")
    url, seconds = c["url"], c["seconds"]
    variants, verified = c["variants"], c["confirmed_variants"]
    if not isinstance(url, str) or len(url) > 8192:
        raise ValueError("Invalid URL")
    if type(seconds) not in (int, float) or not math.isfinite(seconds) or not 720 <= seconds <= 1050:
        raise ValueError("Invalid film duration")
    if type(variants) is not int or type(verified) is not int or not 1 <= verified <= variants <= 80:
        raise ValueError("Invalid variant evidence")
    qualities = c.get("qualities")
    if not isinstance(qualities, list) or not 1 <= len(qualities) <= 8 or len(qualities) != verified:
        raise ValueError("Invalid quality list")
    clean = []
    for q in qualities:
        if not isinstance(q, dict):
            raise ValueError("Invalid quality")
        playlist, duration = q["playlist"],q["seconds"]
        height, bandwidth, codecs = q["height"],q["bandwidth"],q["codecs"]
        if not isinstance(playlist,str) or len(playlist.encode())>32768 or "\r" in playlist:
            raise ValueError("Invalid quality master size")
        if type(duration) not in (int,float) or not math.isfinite(duration) or not 720<=duration<=1050:
            raise ValueError("Invalid quality duration")
        if type(height) is not int or not 0<=height<=16384 or type(bandwidth) is not int or not 1<=bandwidth<=1000000000:
            raise ValueError("Invalid quality metrics")
        if not isinstance(codecs,str) or len(codecs)>256:
            raise ValueError("Invalid codecs")
        parsed = parse_manifest(url,playlist.encode())
        if not parsed or parsed.kind!="master" or len(parsed.variants)!=1 or len(parsed.entries)!=1:
            raise ValueError("Not a single-quality master")
        for line in playlist.splitlines():
            if line.startswith("#EXT-X-MEDIA:"):
                media_uri=hls_attrs(line).get("URI")
                if media_uri and not _safe_manifest_url(media_uri):
                    raise ValueError("Invalid auxiliary rendition")
            elif line.startswith("#") and not (line=="#EXTM3U" or line=="#EXT-X-INDEPENDENT-SEGMENTS" or
                    line.startswith(("#EXT-X-STREAM-INF:","#EXT-X-VERSION:"))):
                raise ValueError("Unexpected playlist tag")
            elif line and not line.startswith("#"):
                valid_hls(line)
        clean.append({"playlist":playlist,"seconds":duration,"height":height,"bandwidth":bandwidth,"codecs":codecs})
        if "vod" in q:
            clean[-1]["vod"]=tv_index(parsed.variants[0],q["vod"],duration)
    return {"url": valid_hls(url), "kind": "master", "seconds": seconds,
            "variants": variants, "confirmed_variants": verified,
            "qualities": clean}


def quality_label(q):
    return f"{q['height']}p" if q["height"] else f"{q['bandwidth']/1000000:.1f} Мбит/с"


def tile(title, footer, action, layout="0,0,6,3", **kwargs):
    return {"layout": layout, "title": title, "titleFooter": footer, "action": action, **kwargs}

def page(headline, items, hint=""):
    return {"type": "pages", "headline": headline, "hint": hint, "flag": "sintel-live",
            "template": {"type": "default", "layout": "0,0,6,3"}, "items": items}

def protected_url(endpoint):
    return BASE + "/t/" + TOKEN + "/" + endpoint

def status_url(job_id):
    return protected_url("job-" + job_id + ".json") + "?r=" + secrets.token_hex(4)

def search_action():
    return ("content:request:interaction:"+protected_url("search.json")+
            "?input={INPUT}|default|ru|Поиск фильмов@https://msx.benzac.de/interaction/input.html")


def content():
    items=[
        tile("Поиск фильмов","По названию",search_action(),icon="search",layout="0,0,6,3"),
        tile("Доступные HLS","Открытые фильмы и личный каталог",
             "content:"+protected_url("library.json"),icon="movie",layout="6,0,6,3")
    ]
    with JOB_LOCK:
        job=next(iter(JOBS.values()),None)
        if job is not None:
            items.append(tile("Текущая сессия","Синтел — HLS",
                        "content:"+status_url(job["id"]),layout="0,3,12,2"))
    return page("Dōruwa MSX",items)


def result_page(headline,movies,note=""):
    items=[]
    for movie in movies[:10]:
        key=catalog.register(movie)
        info=" · ".join(filter(None,[movie.year,"HLS" if movie.playable else movie.info or "Каталог"]))
        item={"title":movie.title,"titleFooter":info,
              "action":"content:"+protected_url("movie-"+key+".json")}
        if movie.poster:
            item.update(image=movie.poster,imageFiller="cover")
        else:
            item["icon"]="movie"
        items.append(item)
    if not items:
        items.append({"title":"Новый поиск","icon":"search","action":search_action()})
    return {"type":"pages","headline":headline,"hint":note,
            "template":{"type":"separate","layout":"0,0,3,4","decompress":True},"items":items}


def search_page(query):
    movies,note=catalog.search(query)
    return result_page("Результаты поиска",movies,note or ("Выберите фильм" if movies else "Ничего не найдено."))


def movie_page(key):
    movie=catalog.lookup(key)
    back=tile("Новый поиск","",search_action(),layout="0,6,12,2")
    if not movie:
        return page("Карточка устарела",[back])
    items=[]
    if movie.source=="sintel":
        with JOB_LOCK:
            job=next(iter(JOBS.values()),None)
            action=status_url(job["id"]) if job else protected_url("prepare-"+secrets.token_urlsafe(16)+".json")
        items.append(tile("Получить HLS","Проверка открытого фильма","content:"+action,layout="0,0,12,3"))
    elif movie.streams:
        for i,(label,_) in enumerate(movie.streams):
            items.append(tile(label,"Выбрать качество","content:"+protected_url(f"stream-{key}-{i}.json"),
                              layout=f"{4*(i%3)},{2*(i//3)},4,2"))
    else:
        return page(movie.title,[back]," · ".join(filter(None,[movie.year,movie.info,"Для просмотра добавьте разрешённый HLS в личный каталог."])))
    items.append(back)
    return page(movie.title,items," · ".join(filter(None,[movie.year,"Выберите качество" if movie.streams else movie.info])))


def stream_page(key,index):
    movie=catalog.lookup(key)
    if not movie or not 0<=index<len(movie.streams):
        return page("Поток не найден",[tile("Новый поиск","",search_action())])
    label,_=movie.streams[index]
    return page(movie.title+" — "+label,[
        tile("Воспроизвести",label,"video:resolve:"+protected_url(f"play-{key}-{index}.json"),
             layout="0,0,12,3",playerLabel=movie.title+" — "+label),
        tile("Выбрать другое качество","","content:"+protected_url("movie-"+key+".json"),layout="0,3,12,2")])


def play_stream(key,index,head=False):
    movie=catalog.lookup(key)
    if not movie or not 0<=index<len(movie.streams):
        return {"error":"Поток не найден"}
    if not head:
        print("MSX_LIBRARY_RESOLVE source="+movie.source,flush=True)
    return {"url":valid_hls(movie.streams[index][1])}

def run_capture(job_id):
    vods = {}
    def observed(manifest,raw):
        if manifest.kind=="film-length-vod" and len(raw)<=524288 and len(vods)<8:
            vods[manifest.url] = raw.decode("utf-8-sig")
    def progress(stage):
        if stage in STAGES:
            with JOB_LOCK:
                JOBS[job_id]["phase"] = stage

    def captured(candidates):
        try:
            qlist=[]
            for q in candidates[0]["qualities"]:
                url=q["playlist"].strip().splitlines()[-1]
                if url in vods:
                    q2=dict(q,vod=vods[url])
                    # Check each independently, so a malformed quality does not hide a valid one.
                    try:
                        validated_master([dict(candidates[0],qualities=[q2],confirmed_variants=1)])
                    except (KeyError,ValueError,TypeError,OverflowError,AttributeError):
                        continue
                    qlist.append(q2)
            if not qlist:
                print("VPS_NO_VALID_INDEX",flush=True)
                return
            clean=[validated_master([dict(candidates[0],qualities=qlist,confirmed_variants=len(qlist))])]
        except (KeyError, ValueError, TypeError, OverflowError):
            return
        with JOB_LOCK:
            JOBS[job_id].update(state="ready", links=clean, captured=time.time(),via="vps")
        print("LIVE_CAPTURE_READY count=" + str(len(clean)), flush=True)
    try:
        # Keep the originating browser alive briefly, without relaying media.
        scrape_open_film(max_wait=MAX_CAPTURE_WAIT, on_capture=captured,
                         hold_seconds=HOLD_SECONDS, on_progress=progress, master_only=True, local_chrome=True, vps_delivery=True, on_manifest=observed, require_playback=False)
    except Exception as exc:
        # Never log Playwright exceptions: they may contain secret URLs.
        print("LIVE_CAPTURE_ERROR " + type(exc).__name__, flush=True)
    finally:
        with JOB_LOCK:
            job = JOBS[job_id]
            job["running"] = False
            if job["state"] != "ready":
                job["state"] = "failed"
        print("LIVE_CAPTURE_FINISHED", flush=True)

def prepare(job_id, head=False):
    if not KEY_READY or not CLIENT_READY:
        return content()
    with JOB_LOCK:
        if job_id in JOBS:
            return job_page(job_id)
        active = next((j for j in JOBS.values() if j["running"]), None)
        if active:
            return job_page(active["id"])
        if len(JOBS) >= RUN_LIMIT:
            return page("Лимит тестовых запусков исчерпан", [], "Не расходуем дополнительные кредиты")
        if head:
            return page("Синтел", [], "Запуск только по GET")
        JOBS[job_id] = {"id": job_id, "state": "running", "running": True,
                        "started": time.time(), "phase": "session_start"}
        threading.Thread(target=run_capture, args=(job_id,), daemon=True).start()
    return job_page(job_id)

def job_page(job_id):
    with JOB_LOCK:
        job = JOBS.get(job_id, {}).copy()
    if not job:
        return page("Сессия не найдена", [tile("В меню", "", "content:" + protected_url("content.json"))])
    reload_action = "replace:content:sintel-live:" + status_url(job_id)
    if job["state"] == "running":
        elapsed = max(0, int(time.time() - job["started"]))
        stage = STAGES.get(job.get("phase"), "Ожидаем браузер")
        return page("Получаем свежую HLS-ссылку", [tile("Проверить готовность", f"Прошло {elapsed} сек.", reload_action)],
                    stage + ". Нажми OK для обновления.")
    if job["state"] == "ready":
        age = max(0, int(time.time() - job["captured"]))
        if age <= MAX_LINK_AGE:
            link = job["links"][0]
            items = []
            for n,q in enumerate(link["qualities"]):
                items.append(tile(quality_label(q), f"{q['bandwidth']/1000000:.1f} Мбит/с",
                    "content:"+protected_url(f"quality-{job_id}-{n}.json"),
                    layout=f"{6*(n%2)},{3*(n//2)},6,3"))
            items.append(tile("В меню", "", "content:"+protected_url("content.json"),
                              layout=f"0,{3*((len(link['qualities'])+1)//2)},12,2"))
            return page("Выберите качество",items,
                        f"Проверено {link['confirmed_variants']}/{link['variants']} • выберите качество и нажмите Воспроизвести.")
        return page("Ссылка больше не свежая", [tile("В меню", "Новый запуск по кнопке", "content:" + protected_url("content.json"))])
    return page("Свежая ссылка не найдена", [tile("В меню", "Повторить вручную", "content:" + protected_url("content.json"))],
                "Браузер завершён. Последний этап: " + STAGES.get(job.get("phase"), "неизвестно"))

def quality_page(job_id, index):
    with JOB_LOCK:
        job=JOBS.get(job_id)
        if not job or job["state"]!="ready" or time.time()-job["captured"]>MAX_LINK_AGE:
            return page("Ссылка устарела",[tile("В меню","","content:"+protected_url("content.json"))])
        qs=job["links"][0]["qualities"]
        if not 0<=index<len(qs):
            return page("Качество не найдено",[])
        q=qs[index]
        mins,secs=divmod(int(q["seconds"]),60)
        return page("Синтел — "+quality_label(q),[
            tile("Воспроизвести",f"{mins}:{secs:02d} • {q['bandwidth']/1000000:.1f} Мбит/с",
                 "video:resolve:"+protected_url(f"resolve-{job_id}-{index}.json"),
                 layout="0,0,12,3",playerLabel="Синтел — "+quality_label(q)),
            tile("Выбрать другое качество","","content:"+status_url(job_id),layout="0,3,12,2")])

def resolve(job_id, index, head=False):
    with JOB_LOCK:
        job=JOBS.get(job_id)
        if not job or job["state"]!="ready" or time.time()-job["captured"]>MAX_LINK_AGE:
            return {"error":"Ссылка устарела. Запусти новый тест."}
        qs=job["links"][0]["qualities"]
        if not 0<=index<len(qs):
            return {"error":"Нет такого качества"}
        q=qs[index]
        if not head:
            job.setdefault("selected",{})[index]=time.time()
            print("MSX_RESOLVE_QUALITY "+json.dumps({"height":q["height"],"bandwidth":q["bandwidth"],
                "age_s":round(time.time()-job["captured"],1),"browser_open":job["running"],"via":job.get("via","vps")}),flush=True)
        return {"url":protected_url(f"master-{job_id}-{index}.m3u8")}

def master_playlist(job_id,index,media=False):
    with JOB_LOCK:
        job=JOBS.get(job_id)
        if not job or job["state"]!="ready" or index not in job.get("selected",{}):
            return None
        if time.time()-job["selected"][index]>7200:
            return None
        qs=job["links"][0]["qualities"]
        if not 0<=index<len(qs):
            return None
        q=qs[index]
        if media:
            return q.get("vod")
        if "vod" not in q:
            return q["playlist"]
        rows=q["playlist"].strip().splitlines()
        rows[-1]=protected_url(f"vod-{job_id}-{index}.m3u8")
        return "\n".join(rows)+"\n"


def input_result(message):
    return {"headline": "Dōruwa MSX — тест", "hint": message,
            "template": {"type": "separate", "layout": "0,0,8,2"}, "items": []}

def unlock(value, head=False):
    if not PIN_ENABLED:
        return input_result("Тест не настроен")
    if len(value) != 8 or not value.isascii() or not value.isdigit():
        return input_result("Введите 8 цифр и подтвердите")
    with PIN_LOCK:
        now = time.monotonic()
        FAILURES[:] = [t for t in FAILURES if now - t < 300]
        if len(FAILURES) >= 10:
            return input_result("Слишком много попыток. Подождите 5 минут")
        if not hmac.compare_digest(value, PIN):
            if not head:
                FAILURES.append(now)
            return input_result("Неверный код")
    result = content()
    result["template"]["decompress"] = True
    return result

def entry():
    return {"type": "pages", "headline": "Dōruwa MSX • " + VERSION,
        "template": {"type": "button", "layout": "0,0,6,3"},
        "items": [{"icon": "password", "label": "Ввести код",
                   "action": "content:request:interaction:" + BASE +
                   "/msx/unlock?input={INPUT}|secret:8|en|Код доступа к тесту@https://msx.benzac.de/interaction/input.html"}]}

class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass
    def reply(self, body, status=200, head=False, mime="application/json; charset=utf-8"):
        raw = json.dumps(body, ensure_ascii=False).encode("utf-8") if mime.startswith("application/json") else body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, HEAD, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Content-Type")
        self.send_header("Cache-Control", "no-store, private")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Robots-Tag", "noindex, nofollow, noarchive")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if not head:
            self.wfile.write(raw)
    def handle_get(self, head=False):
        url = urlsplit(self.path)
        path = url.path
        if path == "/healthz":
            return self.reply({"status":"ok", "mode":"catalog-hls-test", "version":VERSION,
                "active":time.time()<EXPIRY, "browser_key_configured":KEY_READY, "playwright_installed":CLIENT_READY,
                "github_bridge":False, "search":True}, head=head)
        if path in ("/", "/msx/start.json", "/msx/entry.json", "/msx/unlock"):
            if time.time() >= EXPIRY:
                return self.reply({"error":"Test expired"}, 410, head)
            if path in ("/", "/msx/start.json"):
                return self.reply({"name":"Dōruwa MSX • VPS NL", "version":VERSION,
                    "parameter":"content:" + BASE + "/msx/entry.json"}, head=head)
            if path == "/msx/entry.json":
                return self.reply(entry(), head=head)
            return self.reply(unlock(parse_qs(url.query).get("input", [""])[0], head), head=head)
        parts = path.split("/")
        if len(parts) != 4 or parts[1] != "t" or not parts[2].isascii() or not hmac.compare_digest(parts[2], TOKEN):
            return self.reply({"error":"Not found"}, 404, head)
        if time.time() >= EXPIRY:
            return self.reply({"error":"Test expired"}, 410, head)
        action = parts[3]
        if action == "start.json":
            return self.reply({"name":"Dōruwa MSX • VPS NL", "version":VERSION,
                               "parameter":"content:" + protected_url("content.json")}, head=head)
        if action == "content.json":
            return self.reply(content(), head=head)
        if action == "search.json":
            return self.reply(result_page("Поиск",[]) if head else search_page(parse_qs(url.query).get("input",[""])[0]),head=head)
        if action == "library.json":
            return self.reply(result_page("Доступные HLS",catalog.local_library()),head=head)
        match = re.fullmatch(r"movie-([A-Za-z0-9_-]{22})\.json",action)
        if match:
            return self.reply(movie_page(match[1]),head=head)
        match = re.fullmatch(r"stream-([A-Za-z0-9_-]{22})-([0-7])\.json",action)
        if match:
            return self.reply(stream_page(match[1],int(match[2])),head=head)
        match = re.fullmatch(r"play-([A-Za-z0-9_-]{22})-([0-7])\.json",action)
        if match:
            return self.reply(play_stream(match[1],int(match[2]),head),head=head)
        match = re.fullmatch(r"prepare-([A-Za-z0-9_-]{22})\.json", action)
        if match:
            return self.reply(prepare(match[1], head), head=head)
        match = re.fullmatch(r"job-([A-Za-z0-9_-]{22})\.json", action)
        if match:
            return self.reply(job_page(match[1]), head=head)
        match = re.fullmatch(r"quality-([A-Za-z0-9_-]{22})-([0-7])\.json", action)
        if match:
            return self.reply(quality_page(match[1],int(match[2])),head=head)
        match = re.fullmatch(r"resolve-([A-Za-z0-9_-]{22})-([0-7])\.json", action)
        if match:
            return self.reply(resolve(match[1],int(match[2]),head),head=head)
        match = re.fullmatch(r"vod-([A-Za-z0-9_-]{22})-([0-7])\.m3u8", action)
        if match:
            vod=master_playlist(match[1],int(match[2]),media=True)
            if vod is None:
                return self.reply({"error":"Index unavailable"},410,head)
            if not head:
                print("MSX_VOD_INDEX index="+match[2]+" segments="+str(vod.count("#EXTINF:")),flush=True)
            return self.reply(vod,head=head,mime="application/vnd.apple.mpegurl")
        match = re.fullmatch(r"master-([A-Za-z0-9_-]{22})-([0-7])\.m3u8", action)
        if match:
            playlist=master_playlist(match[1],int(match[2]))
            if playlist is not None:
                if not head: print("MSX_QUALITY_MASTER_SERVED index="+match[2],flush=True)
                return self.reply(playlist,head=head,mime="application/vnd.apple.mpegurl")
            return self.reply({"error":"Selection not found or expired"},410,head)
        return self.reply({"error":"Not found"}, 404, head)
    def do_GET(self):
        self.handle_get()
    def do_POST(self):
        return self.reply({"error":"Not found"},404)
    def do_HEAD(self):
        self.handle_get(head=True)
    def do_OPTIONS(self):
        return self.reply({}, 200, True)

if __name__ == "__main__":
    print("MSX catalog test " + VERSION + " (quality selection, one-variant Master, no relay)", flush=True)
    print("RUNTIME Python=" + sys.version.split()[0] + " Playwright=" +
          (version("playwright") if CLIENT_READY else "missing"), flush=True)
    ThreadingHTTPServer(("127.0.0.1", int(os.environ.get("PORT", "18080"))), Handler).serve_forever()
DORUWA_MSX_APP_PY
"$ROOT/venv/bin/python" -m py_compile "$STAGE/vps_probe.py" "$STAGE/catalog.py" "$STAGE/msx_app.py"
# Test configuration only. Keep the existing voice/VPN listeners untouched.
if [ -e "$NGINX" ]; then
    cp -a "$NGINX" "$STAGE/nginx.old"
fi
cat >"$NGINX" <<'NGINX_TEST'
server {
    listen 9444 ssl;
    server_name 48.102.12.23;
    ssl_certificate /etc/letsencrypt/live/48.102.12.23/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/48.102.12.23/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    access_log off;
    error_log /var/log/nginx/doruwa-sintel-test-error.log crit;
    location = /msx/start.json {
        proxy_pass http://127.0.0.1:18080/msx/start.json;
    }
    location /sintel-test/ {
        proxy_read_timeout 20s;
        proxy_pass http://127.0.0.1:18080/;
    }
    location / { return 404; }
}
NGINX_TEST
if ! nginx -t; then
    if [ -f "$STAGE/nginx.old" ]; then cp -a "$STAGE/nginx.old" "$NGINX"; else rm -f "$NGINX"; fi
    echo "Nginx test failed; test configuration restored"
    exit 1
fi
systemctl reload nginx
if ! nginx -T 2>/dev/null | grep -E 'listen[[:space:]]+9444 ssl;' >/dev/null; then
    echo "Test configuration is not active"
    exit 1
fi
systemctl stop "$UNIT" 2>/dev/null || true
for n in $(seq 1 12); do
    if ! systemctl show "$UNIT" -p LoadState --value | grep -qx loaded; then break; fi
    sleep 1
done
if ss -H -ltn 'sport = :18080' | grep -q .; then
    echo "Port 18080 is occupied; not starting another test"
    exit 1
fi
install -m 0644 "$STAGE/vps_probe.py" "$STAGE/catalog.py" "$STAGE/msx_app.py" "$ROOT/"
if [ ! -e "$ROOT/catalog.json" ]; then
    printf '[]\n' >"$STAGE/catalog.json"
    install -m 0640 -o root -g "$ACCOUNT" "$STAGE/catalog.json" "$ROOT/catalog.json"
fi
# Regenerate test-only credentials; no credential printed in installer output.
(umask 077; python3 - <<'DORUWA_ENV' > "$CONF"
import secrets,time
print("MSX_TEST_TOKEN="+secrets.token_urlsafe(32))
print("MSX_TEST_PIN="+str(secrets.randbelow(10**8)).zfill(8))
print("MSX_TEST_EXPIRES_AT="+str(int(time.time())+7200))
print("RENDER_EXTERNAL_URL=https://48.102.12.23:9444/sintel-test")
print("PORT=18080")
DORUWA_ENV
)
chmod 0600 "$CONF"
systemctl reset-failed "$UNIT" 2>/dev/null || true
systemd-run --quiet --collect --unit="$UNIT" \
  --property="User=$ACCOUNT" --property="Group=$ACCOUNT" \
  --property="WorkingDirectory=$ROOT" --property="EnvironmentFile=$CONF" \
  --property=MemoryHigh=850M --property=MemoryMax=1100M \
  --property=TasksMax=256 --property=RuntimeMaxSec=7200 --property=TimeoutStopSec=10 \
  --setenv="HOME=$HOMEDIR" --setenv="PYTHONDONTWRITEBYTECODE=1" \
  "$ROOT/venv/bin/python" -u "$ROOT/msx_app.py"
echo "=== LOCAL HEALTH ==="
for n in 1 2 3 4 5; do
    if curl -fsS --max-time 2 http://127.0.0.1:18080/healthz 2>/dev/null; then echo; break; fi
    sleep 1
done
curl -fsS --max-time 3 http://127.0.0.1:18080/healthz >/dev/null
echo "=== MSX TLS ENTRY ==="
curl -fsS --max-time 5 --connect-to 48.102.12.23:9444:127.0.0.1:9444 https://48.102.12.23:9444/msx/start.json
echo
# New exposure is IPv4, test port only, with an automatic two-hour expiry.
if ! nft list set inet vps_filter sintel_test_ports >/dev/null 2>&1; then
    nft add set inet vps_filter sintel_test_ports '{ type inet_service; flags timeout; }'
fi
if ! nft list chain inet vps_filter input | grep -F 'meta nfproto ipv4 tcp dport @sintel_test_ports accept' >/dev/null; then
    nft insert rule inet vps_filter input meta nfproto ipv4 tcp dport @sintel_test_ports accept
fi
if nft get element inet vps_filter sintel_test_ports '{ 9444 }' >/dev/null 2>&1; then
    nft delete element inet vps_filter sintel_test_ports '{ 9444 }'
fi
nft add element inet vps_filter sintel_test_ports '{ 9444 timeout 2h }'
echo "=== CATALOG SEARCH CHECK ==="
"$ROOT/venv/bin/python" - <<'CHECK'
import sys
sys.path.insert(0,"/opt/doruwa-sintel-vps-test")
import catalog
try:
    items=catalog.remote_search("Синтел")
    print("KINOVOD_SEARCH_RESULTS="+str(len(items)))
except Exception as exc:
    print("KINOVOD_SEARCH_ERROR="+type(exc).__name__)
CHECK
echo "=== READY ==="
echo "MSX: 48.102.12.23:9444 (HTTPS)"
echo "PIN: run grep '^MSX_TEST_PIN=' $CONF privately. Do not send PIN in chat."
echo "Temporary test expires in two hours; no HLS capture or video playback started."

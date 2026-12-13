"""Source-neutral playback of authorized, openly published HLS manifests.
Only standard HTML media elements and explicitly configured stream URLs.
"""
import json
import re
import unicodedata
from pathlib import Path
from urllib.parse import urlsplit, urljoin

CONFIG_PATH = Path(__file__).with_name("preview_hls_config.json")


def normalize_title(value):
    return " ".join(unicodedata.normalize("NFKC", str(value)).casefold().split())


def normalize_year(value):
    match = re.search(r"\b(?:19|20)\d{2}\b", str(value))
    return match.group() if match else ""


def validate_hls_url(value):
    if not isinstance(value, str) or not value or len(value) > 2048:
        return None
    if re.search(r"[\s|{}\\]", value):
        return None
    try:
        parts = urlsplit(value)
        host = parts.hostname
        if (parts.scheme != "https" or not host or parts.username or parts.password
                or parts.fragment or not parts.path.lower().endswith(".m3u8")):
            return None
        if host in ("example.com", "example.net", "example.org"):
            return None
    except ValueError:
        return None
    return value


def resolve_stream(title, year, config_path=None):
    """Match one exact title/year and return its configured direct HLS URL."""
    try:
        config = json.loads(Path(config_path or CONFIG_PATH).read_text(encoding="utf-8"))
        entries = config.get("streams", []) if isinstance(config, dict) else []
        if not isinstance(entries, list):
            return None
    except (OSError, ValueError):
        return None

    title_key = normalize_title(title)
    year_key = normalize_year(year)
    if not title_key:
        return None
    matches = [
        item for item in entries
        if isinstance(item, dict)
        and normalize_title(item.get("title", "")) == title_key
        and normalize_year(item.get("year", "")) == year_key
    ]
    if len(matches) != 1:
        return None
    return validate_hls_url(matches[0].get("url"))


def playback_action(title, year, config_path=None):
    url = resolve_stream(title, year, config_path)
    return "video:" + url if url else None

def https_origin(value):
    """Normalize a trusted HTTPS origin; reject credentials and nonstandard ports."""
    try:
        parts = urlsplit(value)
        if parts.scheme != "https" or not parts.hostname or parts.username or parts.password:
            return None
        if parts.port not in (None, 443):
            return None
        return "https://" + parts.hostname.lower()
    except (TypeError, ValueError, AttributeError):
        return None


def load_discovery(config_path=None):
    try:
        data = json.loads(Path(config_path or CONFIG_PATH).read_text(encoding="utf-8"))
        config = data.get("discovery", {})
        if not isinstance(config, dict) or config.get("enabled") is not True:
            return None
        pages = config.get("page_origins", [])
        media = config.get("media_origins", [])
        if not isinstance(pages, list) or not isinstance(media, list):
            return None
        page_origins = {origin for value in pages if (origin := https_origin(value))}
        media_origins = {origin for value in media if (origin := https_origin(value))}
        return page_origins, media_origins
    except (OSError, ValueError, AttributeError, TypeError):
        return None


def discover_public_hls(soup, page_url, config_path=None):
    """Read direct HLS sources declared in standard HTML video markup."""
    allowed = load_discovery(config_path)
    if not allowed or not soup:
        return None
    page_origins, media_origins = allowed
    if https_origin(page_url) not in page_origins:
        return None
    candidates = []
    for element in soup.select("video[src], video source[src]", limit=32):
        raw = element.get("src")
        if not isinstance(raw, str) or not raw.strip():
            continue
        try:
            url = validate_hls_url(urljoin(page_url, raw.strip()))
            if url and https_origin(url) in media_origins and url not in candidates:
                candidates.append(url)
        except ValueError:
            continue
    return candidates[0] if candidates else None


def automatic_playback_action(soup, page_url, config_path=None):
    url = discover_public_hls(soup, page_url, config_path)
    return "video:" + url if url else None

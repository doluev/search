"""Direct playback of explicitly configured, authorized HLS URLs.
No upstream player scraping, redirects, proxying, or credential handling.
"""
import json
import re
import unicodedata
from pathlib import Path
from urllib.parse import urlsplit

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

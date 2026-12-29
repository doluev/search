"""Read explicitly published series metadata, not media/player endpoints."""
import json
import re
from urllib.parse import urlsplit
from bs4 import BeautifulSoup
import requests

def objects(value):
    if isinstance(value, dict):
        yield value
        for child in value.values():
            if isinstance(child, (dict,list)):
                yield from objects(child)
    elif isinstance(value,list):
        for child in value:
            yield from objects(child)

def kind(node, expected):
    types = node.get("@type", [])
    if isinstance(types,str):
        types = [types]
    return isinstance(types,list) and any(isinstance(t,str) and t.rsplit("/",1)[-1] == expected for t in types)

def number(value):
    if isinstance(value,bool):
        return None
    if isinstance(value,int):
        return value if 0 <= value <= 10000 else None
    if isinstance(value,str) and re.fullmatch(r"[0-9]{1,5}",value.strip()):
        n = int(value)
        return n if n <= 10000 else None
    return None

def seq(value):
    return value if isinstance(value,list) else [value] if isinstance(value,dict) else []

def label(value):
    return value.strip()[:400] if isinstance(value,str) else ""

def parse_series(soup, page_url=""):
    series = []
    nodes = []
    for script in soup.select('script[type="application/ld+json"]')[:30]:
        raw = script.string or script.get_text()
        if not raw or len(raw) > 500000:
            continue
        try:
            nodes.extend(objects(json.loads(raw)))
        except (ValueError, RecursionError):
            continue
    series = [n for n in nodes if kind(n,"TVSeries")]
    path = urlsplit(page_url).path.lower()
    if not series and not (path.startswith(("/serial/", "/tv_show/")) or soup.select_one('[itemtype$="/TVSeries"]')):
        return None
    root = series[0] if series else {}
    index = {n["@id"]:n for n in nodes if isinstance(n.get("@id"),str) and len(n)>1}
    def expand(node):
        if isinstance(node,dict) and isinstance(node.get("@id"),str):
            return {**index.get(node["@id"],{}), **node}
        return node
    seasons = {}
    for season in seq(root.get("containsSeason", root.get("season")))[:200]:
        season = expand(season)
        if not isinstance(season,dict):
            continue
        sn = number(season.get("seasonNumber"))
        if sn is None:
            continue
        out = seasons.setdefault(sn,{})
        for episode in seq(season.get("episode", season.get("episodes")))[:1000]:
            episode = expand(episode)
            if not isinstance(episode,dict):
                continue
            en = number(episode.get("episodeNumber"))
            if en is not None:
                out[en] = {"number":en,"name":label(episode.get("name")),"description":label(episode.get("description"))}
    for episode in seq(root.get("episode", root.get("episodes")))[:1000]:
        episode = expand(episode)
        if not isinstance(episode,dict):
            continue
        season = expand(episode.get("partOfSeason"))
        sn = number(season.get("seasonNumber")) if isinstance(season,dict) else number(episode.get("seasonNumber"))
        en = number(episode.get("episodeNumber"))
        if sn is not None and en is not None:
            seasons.setdefault(sn,{})[en] = {"number":en,"name":label(episode.get("name")),"description":label(episode.get("description"))}
    return {"metadata_source":"catalog","seasons":[{"number":n,"episodes":[episodes[e] for e in sorted(episodes)]} for n,episodes in sorted(seasons.items())],"declared_seasons":number(root.get("numberOfSeasons")),"declared_episodes":number(root.get("numberOfEpisodes"))}


def tvmaze_metadata(title, year, session=requests):
    """Independent episode metadata only; require unambiguous exact title/year."""
    if not isinstance(title,str) or not title.strip() or not re.fullmatch(r"\d{4}",str(year)):
        return None
    def key(value):
        return " ".join(str(value).casefold().split())
    try:
        response=session.get("https://api.tvmaze.com/search/shows",params={"q":title},timeout=(2,4))
        response.raise_for_status()
        matches=[]
        for row in response.json()[:30]:
            show=row.get("show",{})
            if key(show.get("name"))==key(title) and str(show.get("premiered") or "")[:4]==str(year) and isinstance(show.get("id"),int):
                matches.append(show)
        if len(matches)!=1:
            return None
        show=matches[0]
        response=session.get(f"https://api.tvmaze.com/shows/{show['id']}/episodes",timeout=(2,4))
        response.raise_for_status()
        seasons={}
        for ep in response.json()[:10000]:
            sn,en=number(ep.get("season")),number(ep.get("number"))
            if sn is None or en is None:
                continue
            seasons.setdefault(sn,{})[en]={"number":en,"name":label(ep.get("name")),"description":"","airdate":label(ep.get("airdate"))}
        if not seasons:
            return None
        return {"metadata_source":"TVmaze","seasons":[{"number":sn,"episodes":[eps[en] for en in sorted(eps)]} for sn,eps in sorted(seasons.items())],"declared_seasons":len(seasons),"declared_episodes":sum(map(len,seasons.values()))}
    except (requests.RequestException,ValueError,TypeError,AttributeError,KeyError):
        return None

"""Read explicitly published series metadata, not media/player endpoints."""
import json
import re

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

def parse_series(soup):
    series = []
    for script in soup.select('script[type="application/ld+json"]')[:30]:
        raw = script.string or script.get_text()
        if not raw or len(raw) > 500000:
            continue
        try:
            series.extend(n for n in objects(json.loads(raw)) if kind(n,"TVSeries"))
        except (ValueError, RecursionError):
            continue
    if not series:
        return None
    root = series[0]
    seasons = {}
    for season in seq(root.get("containsSeason", root.get("season")))[:200]:
        if not isinstance(season,dict):
            continue
        sn = number(season.get("seasonNumber"))
        if sn is None:
            continue
        out = seasons.setdefault(sn,{})
        for episode in seq(season.get("episode", season.get("episodes")))[:1000]:
            if not isinstance(episode,dict):
                continue
            en = number(episode.get("episodeNumber"))
            if en is not None:
                out[en] = {"number":en,"name":label(episode.get("name")),"description":label(episode.get("description"))}
    for episode in seq(root.get("episode", root.get("episodes")))[:1000]:
        if not isinstance(episode,dict):
            continue
        season = episode.get("partOfSeason")
        sn = number(season.get("seasonNumber")) if isinstance(season,dict) else number(episode.get("seasonNumber"))
        en = number(episode.get("episodeNumber"))
        if sn is not None and en is not None:
            seasons.setdefault(sn,{})[en] = {"number":en,"name":label(episode.get("name")),"description":label(episode.get("description"))}
    return {"seasons":[{"number":n,"episodes":[episodes[e] for e in sorted(episodes)]} for n,episodes in sorted(seasons.items())],"declared_seasons":number(root.get("numberOfSeasons")),"declared_episodes":number(root.get("numberOfEpisodes"))}

"""Independent release metadata from the official TMDB API (no playback links)."""
import datetime as dt
import os
import re
import threading
import time

import requests

_cache = {}
_lock = threading.Lock()
TTL = 6 * 3600

def recent_titles(kind):
    if kind not in ("movie","tv"):
        raise ValueError("Invalid media type")
    with _lock:
        now = time.monotonic()
        old = _cache.get(kind)
        if old and now - old[0] < TTL:
            return old[1]
        token = os.environ.get("TMDB_READ_TOKEN","").strip()
        if not token:
            return []
        end = dt.date.today()
        start = end - dt.timedelta(days=90)
        field = "primary_release_date" if kind == "movie" else "first_air_date"
        params = {"language":"ru-RU","include_adult":"false","sort_by":"popularity.desc",
                  field+".gte":start.isoformat(),field+".lte":end.isoformat(),"page":1}
        try:
            r = requests.get("https://api.themoviedb.org/3/discover/"+kind,params=params,
                             headers={"Authorization":"Bearer "+token,"Accept":"application/json"},
                             timeout=(3,8),allow_redirects=False)
            if r.status_code != 200:
                raise ValueError("TMDB HTTP error")
            rows = r.json()["results"]
            out = []
            seen = set()
            for row in rows[:20]:
                ident = row.get("id")
                title = row.get("title" if kind=="movie" else "name")
                date = row.get("release_date" if kind=="movie" else "first_air_date","")
                if not isinstance(ident,int) or ident <= 0 or ident in seen or not isinstance(title,str) or not title.strip() or not isinstance(date,str) or not start.isoformat() <= date <= end.isoformat() or row.get("adult"):
                    continue
                seen.add(ident)
                poster = row.get("poster_path") or ""
                image = "https://image.tmdb.org/t/p/w342"+poster if isinstance(poster,str) and re.fullmatch(r"/[A-Za-z0-9_.-]+",poster) else ""
                votes = row.get("vote_count",0)
                rating = row.get("vote_average",0)
                out.append({"id":ident,"title":title[:200],"subtitle":str(row.get("original_title" if kind=="movie" else "original_name") or title)[:200],
                            "text":str(row.get("overview") or "Описание отсутствует")[:2000],
                            "rating":f"TMDB: {rating:.1f}" if isinstance(votes,int) and votes>0 and isinstance(rating,(int,float)) else "Рейтинг: нет данных",
                            "year":date[:10],"genres":"","image":image})
            _cache[kind] = (now,out)
            return out
        except (requests.RequestException,ValueError,TypeError,KeyError):
            if old and now-old[0]<86400:
                return old[1]
            raise

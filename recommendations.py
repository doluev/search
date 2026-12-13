"""Independent release metadata from the official TMDB API (no playback links)."""
import datetime as dt
from collections import OrderedDict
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
                            "year":date[:10],"genres":"","image":image,"backdrop":backdrop_url(row.get("backdrop_path"))})
            _cache[kind] = (now,out)
            return out
        except (requests.RequestException,ValueError,TypeError,KeyError):
            if old and now-old[0]<86400:
                return old[1]
            raise

# Resolve artwork only when a film receives focus. Match exact title AND year;
# ambiguous matches or missing artwork safely fall back to the local theme.
_backdrops = OrderedDict()
_backdrop_lock = threading.Lock()
_backdrop_slots = threading.BoundedSemaphore(2)

def backdrop_url(path):
    return "https://image.tmdb.org/t/p/w1280"+path if isinstance(path,str) and re.fullmatch(r"/[A-Za-z0-9_.-]+",path) else ""

def normalized(value):
    return re.sub(r"[^\w]+"," ",str(value or "").casefold().replace("ё","е")).strip()

def find_backdrop(title, year):
    token=os.environ.get("TMDB_READ_TOKEN","").strip()
    if not token or not title or not re.fullmatch(r"(?:19|20)\d{2}",year):
        return ""
    key=(normalized(title),year)
    now=time.monotonic()
    with _backdrop_lock:
        cached=_backdrops.get(key)
        if cached and now-cached[0] < (86400 if cached[1] else 900):
            _backdrops.move_to_end(key)
            return cached[1]
    if not _backdrop_slots.acquire(blocking=False):
        return ""
    try:
        try:
            resp=requests.get("https://api.themoviedb.org/3/search/multi",params={"query":title,"language":"ru-RU","include_adult":"false","page":1},headers={"Authorization":"Bearer "+token,"Accept":"application/json"},timeout=(2,4),allow_redirects=False)
            if resp.status_code!=200:
                return ""
            candidates={}
            for row in resp.json().get("results",[])[:20]:
                kind=row.get("media_type")
                if kind not in ("movie","tv") or row.get("adult"):
                    continue
                names=(row.get("title"),row.get("original_title")) if kind=="movie" else (row.get("name"),row.get("original_name"))
                date=row.get("release_date" if kind=="movie" else "first_air_date") or ""
                if key[0] in map(normalized,names) and isinstance(date,str) and date[:4]==year:
                    candidates[(kind,row.get("id"))]=backdrop_url(row.get("backdrop_path"))
            result=next(iter(candidates.values())) if len(candidates)==1 else ""
        except (requests.RequestException,ValueError,TypeError,AttributeError):
            return ""
        with _backdrop_lock:
            _backdrops[key]=(now,result)
            _backdrops.move_to_end(key)
            while len(_backdrops)>256:
                _backdrops.popitem(last=False)
        return result
    finally:
        _backdrop_slots.release()

def discover_titles(kind="movie", year="", country="", rating="", page=1, sort="popularity"):
    """One bounded page of TMDB metadata; no stream or availability claims."""
    token=os.getenv("TMDB_READ_TOKEN","").strip()
    if not token:
        return [],0
    if kind not in ("movie","tv") or sort not in ("popularity","rating","year") or not 1<=page<=500:
        raise ValueError("Invalid catalog parameters")
    field="primary_release_date" if kind=="movie" else "first_air_date"
    p={"language":"ru-RU","include_adult":"false","page":page,"sort_by":{"popularity":"popularity.desc","rating":"vote_average.desc","year":field+".desc"}[sort],field+".lte":dt.date.today().isoformat()}
    if year:
        if not re.fullmatch(r"(?:19|20)\d{2}",year): raise ValueError("Invalid year")
        y=int(year)
        p[field+".gte"]=f"{y}-01-01"
        p[field+".lte"]=min(f"{y+9 if y%10==0 else y}-12-31",dt.date.today().isoformat())
    if country:
        if not re.fullmatch(r"[A-Z]{2}",country): raise ValueError("Invalid country")
        p["with_origin_country"]=country
    if rating:
        if rating not in ("6","7","8","9"): raise ValueError("Invalid rating")
        p["vote_average.gte"]=rating
        p["vote_count.gte"]=20
    elif sort=="rating":
        p["vote_count.gte"]=20
    resp=requests.get("https://api.themoviedb.org/3/discover/"+kind,params=p,headers={"Authorization":"Bearer "+token,"Accept":"application/json"},timeout=(3,8),allow_redirects=False)
    resp.raise_for_status()
    payload=resp.json()
    rows=[]
    for row in payload.get("results",[])[:20]:
        title=row.get("title" if kind=="movie" else "name")
        if not isinstance(title,str) or not title.strip() or row.get("adult"): continue
        poster=row.get("poster_path")
        date=str(row.get("release_date" if kind=="movie" else "first_air_date") or "")
        score=row.get("vote_average")
        rows.append({"title":title[:200],"year":date[:10],"rating":f"{score:.1f}" if isinstance(score,(int,float)) and row.get("vote_count",0)>0 else "—","image":"https://image.tmdb.org/t/p/w342"+poster if isinstance(poster,str) and re.fullmatch(r"/[A-Za-z0-9_.-]+",poster) else "","backdrop":backdrop_url(row.get("backdrop_path"))})
    return rows,min(500,max(0,int(payload.get("total_pages",0))))

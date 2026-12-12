"""Read only published catalog metadata; no browser, streams or playback."""
import requests
from bs4 import BeautifulSoup
from urllib.parse import urljoin, urlsplit
from series_metadata import parse_series
import server
base = server.get_domain()
for query in ("Шерлок", "Доктор Хаус"):
    try:
        r = requests.get(base+"/search",params={"query":query},timeout=(3,10),headers={"User-Agent":"Mozilla/5.0"})
        r.raise_for_status()
        soup = BeautifulSoup(r.text,"html.parser")
        for a in soup.select("ul.items.with_spacer li.item .title a[href]")[:2]:
            url = urljoin(base,a["href"])
            if urlsplit(url).netloc != urlsplit(base).netloc or urlsplit(url).scheme != "https":
                continue
            detail = requests.get(url,timeout=(3,10),headers={"User-Agent":"Mozilla/5.0"})
            detail.raise_for_status()
            meta = parse_series(BeautifulSoup(detail.text,"html.parser"))
            print("SERIES PROBE:",a.get_text(strip=True),"structured:",meta is not None,"seasons:",len(meta["seasons"]) if meta else 0,flush=True)
    except requests.RequestException as exc:
        print("SERIES PROBE UNAVAILABLE:",type(exc).__name__,flush=True)

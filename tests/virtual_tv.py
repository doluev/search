"""Render actual MSX web client against the application's isolated Flask routes.
Default: synthetic fixtures. MSX_LIVE_METADATA=1: real catalog metadata only; no playback."""
import os, json, tempfile, time, base64, datetime
from pathlib import Path
from unittest.mock import patch, Mock
from urllib.parse import urlsplit, urlencode
from playwright.sync_api import sync_playwright
from PIL import Image, ImageDraw

live=os.getenv("MSX_LIVE_METADATA")=="1"
out=Path("tv-live-screenshots" if live else "tv-screenshots")
out.mkdir(exist_ok=True)
with tempfile.TemporaryDirectory() as d:
    os.environ.update(CACHE_DB=d+"/test.sqlite3",MSX_API_TOKEN="test-admin",
                      BASE_URL="https://msx-test.invalid",TMDB_READ_TOKEN="test-only")
    import server
    token=server.issue_user("visual-test")
    client=server.app.test_client()
    q={"token":token}
    def poster(n):
        return f"https://msx-test.invalid/poster/{n}.png"
    titles=["Северное сияние","Последний маяк","Орбита","Дорога домой","Тихий океан","Город будущего"]
    def html(n):
        return f'<h1>{titles[n]}</h1><div class="poster"><img src="{poster(n)}"></div><div class="info_item"><span class="key">год</span><span class="value">2026</span></div><div class="body" itemprop="description">Учебный фильм о путешествии и открытиях. Данные созданы специально для проверки интерфейса.</div>'
    with server.database() as db:
        owner=db.execute("SELECT id FROM users WHERE name='visual-test'").fetchone()[0]
    if live:
        ids=[]
        titles=[]
        metadata=[]
        for query in ("Гамлет","Дюна","Интерстеллар","Начало"):
            r=client.get("/input",query_string={**q,"input":query})
            assert r.status_code==200, (query,r.status_code)
            candidates=[i for i in r.json["items"] if "/search/" in i.get("action","")]
            assert candidates,query
            mid=int(urlsplit(candidates[0]["action"].removeprefix("content:")).path.split("/")[-1].split(".")[0])
            with patch("server.start_async_parsing"):
                detail=client.get(f"/search/{mid}.json",query_string=q)
            assert detail.status_code==200,(query,detail.status_code)
            card=detail.json["pages"][0]["items"][0]
            m={"title":detail.json["headline"],"image":card.get("image",""),"year":card.get("titleFooter","")}
            ids.append(mid)
            titles.append(m["title"])
            metadata.append(m)
            assert client.post(f"/watchlist/add/{mid}",query_string=q).status_code==200
            if len(ids)<=2:
                assert client.post(f"/favorites/add/{mid}",query_string=q).status_code==200
        with server.database() as db:
            db.execute("INSERT INTO watch_history(owner_id,catalog_key,metadata,playback_id,session_time,updated,state) VALUES(?,?,?,?,?,?,?)",(owner,"live-demo",json.dumps(metadata[0]),"test",time.time(),time.time(),1))
        records=[]
        (out/"metadata.json").write_text(json.dumps(metadata,ensure_ascii=False,indent=2),encoding="utf-8")
    else:
        ids=[]
        for n in range(6):
            mid=server.cache_movie("https://example.org/fixture/"+str(n),"8.2",owner)
            with patch("server.requests.get",return_value=Mock(text=html(n))),patch("server.start_async_parsing"):
                assert client.get(f"/search/{mid}.json",query_string=q).status_code==200
            ids.append(mid)
            if n in (1,2,3):
                assert client.post(f"/watchlist/add/{mid}",query_string=q).status_code==200
            if n in (0,4):
                assert client.post(f"/favorites/add/{mid}",query_string=q).status_code==200
        with server.database() as db:
            db.execute("INSERT INTO watch_history(owner_id,catalog_key,metadata,playback_id,session_time,updated,state) VALUES(?,?,?,?,?,?,?)",(owner,"fixture",json.dumps({"title":titles[0],"image":poster(0)}),"fixture",time.time(),time.time(),1))
        records=[{"id":i+1,"title":t,"image":poster(i),"year":"2026","text":"Тестовая карточка","rating":"TMDB: 8.2","subtitle":t,"genres":""} for i,t in enumerate(titles)]
    images={}
    import io
    for i in range(6):
        img=Image.new("RGB",(360,540),[(35,70,100),(95,63,45),(35,90,82),(85,48,88),(32,60,90),(102,78,43)][i])
        draw=ImageDraw.Draw(img)
        for y in range(540):
            c=tuple(int(v*(1-y/850)) for v in img.getpixel((0,0)))
            draw.line((0,y,360,y),fill=c)
        draw.ellipse((95,65,265,235),fill=(205,193,148))
        draw.polygon([(0,540),(0,420),(100,220),(190,370),(270,180),(360,400),(360,540)],fill=(16,25,38))
        draw.text((25,480),f"DEMO {i+1:02d}",fill="white")
        b=io.BytesIO();img.save(b,format="PNG");images[i]=b.getvalue()
    cors={"Access-Control-Allow-Origin":"*","Access-Control-Allow-Methods":"GET, POST, OPTIONS","Access-Control-Allow-Headers":"*","Access-Control-Allow-Private-Network":"true"}
    with sync_playwright() as p:
        browser=p.chromium.launch(headless=True)
        for width,height in ([(1920,1080)] if live else [(1920,1080),(3840,2160)]):
            context=browser.new_context(viewport={"width":width,"height":height},device_scale_factor=1)
            page=context.new_page()
            logs=[]
            backdrop_requests=[]
            page.on("pageerror",lambda e:logs.append(str(e)))
            def route(r):
                u=urlsplit(r.request.url)
                if r.request.method=="OPTIONS":
                    return r.fulfill(status=204,headers=cors)
                if u.path.startswith("/demo-background/"):
                    n=int(u.path.rsplit("/",1)[1].split(".")[0])
                    backdrop_requests.append(n)
                    colors=["#17495d","#643448","#145951","#4e406b","#315775","#80542f"]
                    svg=f'<svg xmlns="http://www.w3.org/2000/svg" width="1920" height="1080" viewBox="0 0 1920 1080"><defs><linearGradient id="g" x2="1" y2="1"><stop stop-color="#081320"/><stop offset="1" stop-color="{colors[n]}"/></linearGradient></defs><rect width="1920" height="1080" fill="url(#g)"/><circle cx="1420" cy="320" r="200" fill="{colors[n]}"/><path d="M0 1080L440 390 800 720 1120 460 1920 900V1080Z" fill="#121e30"/></svg>'
                    return r.fulfill(status=200,headers=cors,content_type="image/svg+xml",body=svg)
                if u.path.startswith("/poster/"):
                    n=int(u.path.rsplit("/",1)[1].split(".")[0])
                    return r.fulfill(status=200,headers=cors,content_type="image/png",body=images[n])
                if u.path.startswith("/ui/") and u.path not in ("/ui/resolve-backdrop","/ui/settings.json","/ui/theme"):
                    resp=client.get(u.path)
                    return r.fulfill(status=resp.status_code,headers=cors,content_type=resp.content_type,body=resp.data)
                if live and u.path=="/video.json":
                    return r.fulfill(status=403,headers=cors,body="Playback disabled in metadata test")
                with patch("server.recent_titles",return_value=records),patch("server.start_async_parsing"),patch("server.find_backdrop",side_effect=lambda title,year: "" if live or title not in titles else server.BASE_URL+f"/demo-background/{titles.index(title)}.svg"):
                    resp=client.open(u.path+("?" + u.query if u.query else ""),method=r.request.method,data=r.request.post_data)
                r.fulfill(status=resp.status_code,headers=cors,content_type=resp.content_type,body=resp.data)
            context.route("https://msx-test.invalid/**",route)
            def capture(name,path,expected):
                target=server.BASE_URL+path+("&" if "?" in path else "?")+urlencode(q)
                page.goto("https://msx.benzac.de/?"+urlencode({"start":"content:"+target,"animate":"0"}),wait_until="domcontentloaded",timeout=60000)
                page.get_by_text(expected,exact=True).first.wait_for(state="visible",timeout=30000)
                page.wait_for_timeout(2200 if live else 800)
                page.screenshot(path=str(out/f"{width}-{name}.png"))
                print(f"MSX RENDER {width} {name}: PASS",flush=True)
            try:
                capture("appearance","/ui/settings.json","Включить скругления MSX")
                # The official browser emulator has a remote overlay which
                # intercepts pointer events. Exercise the TV keyboard path.
                before=page.evaluate("""() => Object.fromEntries(Object.entries(localStorage))""")
                for _ in range(3):
                    page.keyboard.press("ArrowDown")
                    page.wait_for_timeout(200)
                page.screenshot(path=str(out/f"{width}-rounded-selected.png"))
                page.keyboard.press("Enter")
                page.wait_for_timeout(1000)
                page.screenshot(path=str(out/f"{width}-rounded-result.png"))
                after=page.evaluate("""() => Object.fromEntries(Object.entries(localStorage))""")
                # Do not log account credentials or the full localStorage.
                def rounded_values(store):
                    result=[]
                    def visit(obj):
                        if isinstance(obj,dict):
                            for k,val in obj.items():
                                if "roundedstyle" in k.lower().replace("_",""):
                                    result.append(val)
                                elif isinstance(val,(dict,list)):
                                    visit(val)
                        elif isinstance(obj,list):
                            for val in obj:
                                visit(val)
                    for k,val in store.items():
                        if "roundedstyle" in k.lower().replace("_",""):
                            result.append(val)
                        try:
                            visit(json.loads(val))
                        except (ValueError,TypeError):
                            pass
                    return result
                print("ROUNDED BEFORE",rounded_values(before),"AFTER",rounded_values(after),flush=True)
                # Record actual rendered radii rather than merely the JSON flag.

                capture("home","/home.json",titles[0])
                radii=page.evaluate("""() => Array.from(document.querySelectorAll('[class*="content-item"]')).filter(e=>e.getBoundingClientRect().width>40 && e.getBoundingClientRect().height>40).map(e=>({cls:e.className,radius:getComputedStyle(e).borderTopLeftRadius})).filter(x=>parseFloat(x.radius)>0).slice(0,20)""")
                (out/f"{width}-rounded-check.json").write_text(json.dumps({"before":rounded_values(before),"after":rounded_values(after),"radii":radii},ensure_ascii=False),encoding="utf-8")
                print("ROUNDED RENDER",json.dumps(radii),flush=True)
                page.keyboard.press("ArrowRight")
                page.wait_for_timeout(600)
                page.screenshot(path=str(out/f"{width}-home-focus.png"))
                if live:
                    capture("search","/input?"+urlencode({"input":"Гамлет"}),"Гамлет")
                page.keyboard.press("ArrowRight")
                page.keyboard.press("ArrowDown")
                page.wait_for_timeout(400)
                page.screenshot(path=str(out/f"{width}-remote-focus.png"))
                capture("film",f"/search/{ids[0]}.json","Смотреть")
                assert page.get_by_text("Смотреть",exact=True).count()==1, "Duplicate play label"
                if live:
                    assert page.get_by_text("РЕЙТИНГ:",exact=False).count() <= 1, "Duplicate rating"
                capture("watchlist","/watchlist.json",titles[1])
                if not live:
                    page.keyboard.press("ArrowRight")
                    page.wait_for_timeout(1500)
                    page.screenshot(path=str(out/f"{width}-watchlist-focus.png"))
                    assert backdrop_requests, "No synthetic backdrop fetched by MSX"
                    print("SYNTHETIC BACKDROP REQUESTS",backdrop_requests,flush=True)
                capture("favorites","/favorites.json",titles[0])
                if not live:
                    capture("new","/new.json?kind=movie","Северное сияние")
                capture("settings","/preferences.json","Проверка телевизора")
            except Exception:
                page.screenshot(path=str(out/f"{width}-failure.png"))
                raise
            finally:
                (out/f"{width}-browser-errors.txt").write_text("\n".join(logs),encoding="utf-8")
                context.close()
        browser.close()

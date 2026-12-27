#!/usr/bin/env python3
"""Read only HLS indexes plus segment HEAD status. Never print signed paths."""
import json,re,sys,urllib.request,urllib.error
from pathlib import Path
from urllib.parse import urlsplit,urljoin

def main():
    conf=dict(row.split('=',1) for row in Path('/etc/doruwa-msx/access.env').read_text().splitlines() if '=' in row)
    base=conf['MSX_BASE'].rstrip('/')
    token=conf['MSX_TOKEN']
    opener=urllib.request.build_opener(urllib.request.ProxyHandler({}))
    def actual(u):
        if u.startswith(base+'/'):return 'http://127.0.0.1:18081'+u[len(base):]
        if urlsplit(u).scheme!='https':raise ValueError('Not HTTPS')
        return u
    def req(u,method):
        try:return opener.open(urllib.request.Request(actual(u),method=method,headers={'User-Agent':'Mozilla/5.0'}),timeout=7)
        except urllib.error.HTTPError as e:
            print('HTTP_ERROR',method,urlsplit(u).hostname,e.code,flush=True)
        except Exception as e:
            print('NETWORK_ERROR',method,urlsplit(u).hostname,type(e).__name__,flush=True)
        return None

    if len(sys.argv)>1:
        name=sys.argv[1]
        if not re.fullmatch(r'single-[A-Za-z0-9_-]{22}-\d{1,2}\.m3u8',name):raise ValueError('Invalid playlist name')
        start=base+'/t/'+token+'/'+name
    else:
        rr=opener.open(urllib.request.Request('http://127.0.0.1:18081/t/'+token+'/last.json',headers={'X-Local-View':'1'}),timeout=5)
        with rr:data=json.load(rr)
        if not data.get('links'):
            print('NO_FRESH_JOB');return
        print('TITLE',data.get('title',''))
        start=data['links'][min(1,len(data['links'])-1)]['url']

    def manifest(u,depth=0):
        if depth>3:return
        r=req(u,'GET')
        if not r:return
        with r:
            header=r.read(7)
            print('PLAYLIST_HTTP',r.status,'host='+str(urlsplit(u).hostname),'mime='+r.headers.get_content_type(),flush=True)
            if header!=b'#EXTM3U':
                print('NOT_HLS');return
            body=header+r.read(1048576)
            if len(body)>1048576:print('INDEX_TOO_LARGE');return
            origin=u if u.startswith(base+'/') else r.geturl()
        lines=[l.strip() for l in body.decode('utf-8-sig',errors='replace').splitlines() if l.strip()]
        variants=[]
        for i,line in enumerate(lines[:-1]):
            if line.startswith('#EXT-X-STREAM-INF:') and not lines[i+1].startswith('#'):
                codecs=re.search(r'CODECS="([^"]*)"',line)
                res=re.search(r'RESOLUTION=(\d+x\d+)',line)
                print('VARIANT',res[1] if res else 'unknown',codecs[1] if codecs else 'unknown')
                variants.append(urljoin(origin,lines[i+1]))
        if variants:
            print('MASTER',len(variants),'first_child_host='+str(urlsplit(variants[0]).hostname),flush=True)
            manifest(variants[0],depth+1)
            return
        segments=[urljoin(origin,l) for l in lines if not l.startswith('#')]
        duration=sum(float(v) for v in re.findall(r'(?m)^#EXTINF:([\d.]+)',body.decode(errors='replace')))
        print('MEDIA',len(segments),'seconds='+str(round(duration,1)),'endlist='+str('#EXT-X-ENDLIST' in lines),flush=True)
        for i in sorted(set([0,len(segments)//2,len(segments)-1])) if segments else []:
            print('SEGMENT',i+1,'host='+str(urlsplit(segments[i]).hostname),flush=True)
            response=req(segments[i],'HEAD')
            if response:
                with response:print('SEGMENT_HEAD',response.status,'mime='+response.headers.get_content_type(),flush=True)
    manifest(start)

try:main()
except Exception as e:
    print('DIAGNOSTIC_ERROR',type(e).__name__,flush=True)
    sys.exit(1)

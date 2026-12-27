#!/bin/bash
set -Eeuo pipefail
umask 077
[ "$(id -u)" -eq 0 ] || { echo "Run as root";exit 1; }
d=/opt/doruwa-msx/current
s=doruwa-msx.service
[ -f "$d/msx_app.py" ] && [ -f "$d/check.py" ] || { echo "MSX 2.0.0 not installed";exit 1; }
if grep -qx 'VERSION = "2.0.1"' "$d/msx_app.py"; then
    echo "NO_PIN_ALREADY_INSTALLED";exit 0
fi
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
python3 - "$d" "$stage" <<'PY'
from pathlib import Path
import sys
src,dst=map(Path,sys.argv[1:3])
def change(s,a,b):
    if s.count(a)!=1:
        raise ValueError("Unexpected installed code: "+a[:70])
    return s.replace(a,b,1)
a=(src/'msx_app.py').read_text()
c=(src/'check.py').read_text()
a=change(a,'VERSION = "2.0.0"','VERSION = "2.0.1"')
a=change(a,'"""PIN-gated MSX search and licensed HLS test; no media proxy."""','"""MSX search and HLS service; no interactive login."""')
a=change(a,'PIN = os.environ.get("MSX_PIN", "")\n','')
a=change(a,'PIN_ENABLED = len(PIN) == 8 and PIN.isascii() and PIN.isdigit()\n','')
a=change(a,'PIN_LOCK, JOB_LOCK = threading.Lock(), threading.RLock()\nFAILURES, JOBS = [], {}','JOB_LOCK = threading.RLock()\nJOBS = {}')
a=a[:a.index('def input_result(')]+a[a.index('class Handler('):]
a=change(a,'"parameter":"content:" + BASE + "/msx/entry.json"','"parameter":"content:" + protected_url("content.json")')
a=change(a,'''            if path == "/msx/entry.json":
                return self.reply(entry(), head=head)
            return self.reply(unlock(parse_qs(url.query).get("input", [""])[0], head), head=head)''','''            return self.reply(content(), head=head)''')
c=change(c,"assert start['version']=='2.0.0'","assert start['version']=='2.0.1'")
c=change(c,'''    assert follow({'action':start['parameter']})['items']
    menu=get(base+'/msx/unlock?input='+conf['MSX_PIN'])''','''    menu=follow({'action':start['parameter']})''')
for name,data in [('msx_app.py',a),('check.py',c)]:
    compile(data,name,'exec')
    (dst/name).write_text(data)
PY
backup=$(mktemp -d /opt/doruwa-msx/no-pin-backup.XXXXXXXX)
cp -a "$d/msx_app.py" "$d/check.py" "$backup/"
rollback() {
    trap - ERR
    cp -a "$backup/msx_app.py" "$backup/check.py" "$d/"
    systemctl restart "$s" || true
    echo "UPDATE_FAILED: restored original files"
    exit 1
}
trap rollback ERR
install -m 0644 "$stage/msx_app.py" "$stage/check.py" "$d/"
systemctl restart "$s"
curl -fs --retry 5 --retry-connrefused --retry-delay 1 --max-time 3 http://127.0.0.1:18081/healthz >/dev/null
python3 "$d/check.py"
trap - ERR
echo "NO_PIN=OK"

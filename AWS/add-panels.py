#!/usr/bin/env python3
"""Adds (or replaces) a block of panels at the bottom of an existing live dashboard. Panels with ids in [idlo, idhi] are
replaced on re-run; nothing else on the dashboard changes. Backs up the dashboard first.
   python3 add-panels.py <dashboard uid> <panels.json> <idlo> <idhi>"""
import base64, json, os, subprocess, sys, time, urllib.request, urllib.error
uid, pf, lo, hi = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/')
pw = base64.b64decode(subprocess.check_output(['kubectl', '-n', 'monitoring', 'get', 'secret', 'grafana', '-o', 'jsonpath={.data.admin-password}'])).decode()
auth = 'Basic ' + base64.b64encode(f'admin:{pw}'.encode()).decode()
def api(path, body=None):
    req = urllib.request.Request(G + path, data=json.dumps(body).encode() if body is not None else None, method='POST' if body is not None else 'GET',
                                 headers={'Authorization': auth, 'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=60) as r: return r.status, json.load(r)
    except urllib.error.HTTPError as e: return e.code, json.loads(e.read() or b'{}')
code, r = api(f'/api/dashboards/uid/{uid}')
if code != 200: sys.exit(f'dashboard {uid} not found (HTTP {code})')
bk = os.path.expanduser('~/grafana-guides/backup'); os.makedirs(bk, exist_ok=True)
json.dump(r, open(f"{bk}/{uid}-{time.strftime('%Y%m%d-%H%M')}.json", 'w'))
d = r['dashboard']; keep = [p for p in d['panels'] if not (lo <= (p.get('id') or 0) <= hi)]
for p in keep:
    if p.get('panels'): p['panels'] = [c for c in p['panels'] if not (lo <= (c.get('id') or 0) <= hi)]
bottom = max([p['gridPos']['y'] + p['gridPos']['h'] for p in keep] + [0])
new = json.load(open(pf))
for p in new: p['gridPos']['y'] += bottom
d['panels'] = keep + new
code, res = api('/api/dashboards/db', {'dashboard': d, 'folderUid': r['meta'].get('folderUid', ''), 'overwrite': False, 'message': f'{os.path.basename(pf)} panels'})
print(f'{uid}: {code} {res.get("status", res.get("message"))} - {len(new)} panels at the bottom')

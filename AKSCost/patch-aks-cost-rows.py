#!/usr/bin/env python3
"""AKS Cost dashboard: 'Month to date by service' and 'Monthly cost (last 12 months)' each get their own full-width row, in place
(by-service first, monthly underneath, everything below moves down). Backs up first. Safe to re-run.
   python3 patch-aks-cost-rows.py"""
import base64, json, os, subprocess, sys, time, urllib.request, urllib.error
UID = 'cabi-aks-cost'
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/')
pw = base64.b64decode(subprocess.check_output(['kubectl', '-n', 'monitoring', 'get', 'secret', 'grafana', '-o', 'jsonpath={.data.admin-password}'])).decode()
auth = 'Basic ' + base64.b64encode(f'admin:{pw}'.encode()).decode()
def api(path, body=None):
    req = urllib.request.Request(G + path, data=json.dumps(body).encode() if body is not None else None, method='POST' if body is not None else 'GET',
                                 headers={'Authorization': auth, 'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=60) as r: return r.status, json.load(r)
    except urllib.error.HTTPError as e: return e.code, json.loads(e.read() or b'{}')
code, r = api(f'/api/dashboards/uid/{UID}')
if code != 200: sys.exit(f'{UID} not found (HTTP {code})')
bk = os.path.expanduser('~/grafana-guides/backup'); os.makedirs(bk, exist_ok=True)
json.dump(r, open(f"{bk}/{UID}-{time.strftime('%Y%m%d-%H%M')}.json", 'w'))
d = r['dashboard']; P = d['panels']
mon = next((p for p in P if p.get('title', '').startswith('Monthly cost (last')), None)
svc = next((p for p in P if p.get('title', '').startswith('Month to date by service')), None)
if not mon or not svc: sys.exit('Monthly cost or Month to date by service panel not found')
y0 = min(mon['gridPos']['y'], svc['gridPos']['y']); h = max(mon['gridPos']['h'], svc['gridPos']['h'])
if svc['gridPos'] == {'x': 0, 'y': y0, 'w': 24, 'h': h} and mon['gridPos'].get('w') == 24:
    sys.exit('already on full-width rows')
# everything below the shared row moves down by one row height
for p in P:
    if p in (mon, svc): continue
    if p['gridPos']['y'] >= y0 + h: p['gridPos']['y'] += h
    elif p['gridPos']['y'] >= y0: p['gridPos']['y'] += h   # anything else on the same row goes below too
svc['gridPos'] = {'x': 0, 'y': y0, 'w': 24, 'h': h}
mon['gridPos'] = {'x': 0, 'y': y0 + h, 'w': 24, 'h': h}
if not mon['title'].endswith('12 months)'): mon['title'] = 'Monthly cost (last 12 months)'
print('  Month to date by service: full width; Monthly cost: full width underneath')
code, res = api('/api/dashboards/db', {'dashboard': d, 'folderUid': r['meta'].get('folderUid', ''), 'overwrite': False, 'message': 'Monthly and reserved-instance charts on full-width rows'})
print(f'{UID}: {code} {res.get("status", res.get("message"))}')

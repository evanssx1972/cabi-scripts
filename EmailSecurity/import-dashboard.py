#!/usr/bin/env python3
"""Imports a dashboard JSON into the on-prem Grafana. Usage: python3 import-dashboard.py <dashboard.json> [folder title contains]
Uses the local Grafana admin (password from the Kubernetes secret, never printed). Safe to re-run (overwrites by uid)."""
import base64, json, os, subprocess, sys, urllib.request, urllib.error
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/')
pw = base64.b64decode(subprocess.check_output(['kubectl', '-n', 'monitoring', 'get', 'secret', 'grafana', '-o', 'jsonpath={.data.admin-password}'])).decode()
auth = 'Basic ' + base64.b64encode(f'admin:{pw}'.encode()).decode()
def api(path, body=None):
    req = urllib.request.Request(G + path, data=json.dumps(body).encode() if body is not None else None, method='POST' if body is not None else 'GET',
                                 headers={'Authorization': auth, 'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=30) as r: return r.status, json.load(r)
    except urllib.error.HTTPError as e: return e.code, json.loads(e.read() or b'{}')
d = json.load(open(sys.argv[1])); d['id'] = None
want = (sys.argv[2] if len(sys.argv) > 2 else '').lower()
_, folders = api('/api/folders?limit=1000')
f = [x for x in folders if want and want in x['title'].lower()]
fuid = f[0]['uid'] if f else ''
print('  folder:', f[0]['title'] if f else 'General')
code, r = api('/api/dashboards/db', {'dashboard': d, 'folderUid': fuid, 'overwrite': True, 'message': os.path.basename(sys.argv[1])})
print('  import:', code, r.get('status', r.get('message')), G + r.get('url', ''))

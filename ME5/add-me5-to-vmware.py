#!/usr/bin/env python3
"""Adds (or refreshes) a storage section (default: ME5; or: add-me5-to-vmware.py sc-panels.json 1001 1099) at the bottom of the VMware dashboard (uid cabi-vmware),
through the Grafana API with the local admin account (password read from the Kubernetes secret, never printed).
Re-runnable: panels in the section's id range (ME5 901-999, SCv3020 1001-1099) are replaced; everything else on the dashboard is left as it is."""
import base64, json, os, subprocess, sys, urllib.request
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/')
UID = os.environ.get('DASH_UID', 'cabi-vmware')
pw = base64.b64decode(subprocess.check_output(['kubectl', '-n', 'monitoring', 'get', 'secret', 'grafana', '-o', 'jsonpath={.data.admin-password}'])).decode()
auth = 'Basic ' + base64.b64encode(f'admin:{pw}'.encode()).decode()
def api(path, body=None):
    req = urllib.request.Request(G + path, data=json.dumps(body).encode() if body else None, method='POST' if body else 'GET',
                                 headers={'Authorization': auth, 'Content-Type': 'application/json'})
    with urllib.request.urlopen(req, timeout=30) as r: return json.load(r)
cur = api(f'/api/dashboards/uid/{UID}')
if cur['meta'].get('provisioned'): sys.exit('dashboard is provisioned - add the panels in its JSON instead')
PF = sys.argv[1] if len(sys.argv) > 1 else 'me5-panels.json'; LO, HI = (int(sys.argv[2]), int(sys.argv[3])) if len(sys.argv) > 3 else (901, 999)
d = cur['dashboard']; new = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), PF)))
keep = [p for p in d.get('panels', []) if not (LO <= int(p.get('id', 0)) <= HI)]
def bottom(p): g = p.get('gridPos', {}); return g.get('y', 0) + g.get('h', 0)
y0 = max([bottom(p) for p in keep] + [0])
for p in new: p['gridPos']['y'] += y0
d['panels'] = keep + new
r = api('/api/dashboards/db', {'dashboard': d, 'folderUid': cur['meta'].get('folderUid', ''), 'overwrite': True, 'message': f'{PF} section (add-me5-to-vmware.py)'})
print(f"  {r.get('status')} - '{d.get('title')}' now has the section from {PF} at the bottom: {G}{r.get('url', '')}")

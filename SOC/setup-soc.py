#!/usr/bin/env python3
"""Installs the SOC dashboard (uid cabi-soc) on the on-prem Grafana. Run on kubernetes-master-01 from a folder holding
   soc-dashboard.json:   python3 setup-soc.py
Needs the NOC set up first (setup-noc.py: cabi:noc_alerts rules + 'Alertmanager (Infinity)' data source).
Does: creates folder '9. SOC'; imports the dashboard. Uses the local Grafana admin (password read from the
Kubernetes secret, never printed). Safe to re-run."""
import base64, json, os, subprocess, sys, urllib.request, urllib.error
HERE = os.path.dirname(os.path.abspath(__file__)); NS = 'monitoring'
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/')
def k(*a): return subprocess.check_output(['kubectl', '-n', NS, *a]).decode()
# find the Alertmanager service (port 9093)
svcs = json.loads(k('get', 'svc', '-o', 'json'))['items']
am = [s['metadata']['name'] for s in svcs if 'alertmanager' in s['metadata']['name'] and any(p.get('port') == 9093 for p in s['spec'].get('ports', []))
      and s['metadata']['name'] != 'alertmanager-operated']
if not am: sys.exit('No Alertmanager service on port 9093 in namespace monitoring')
AMURL = f'http://{am[0]}.{NS}.svc:9093'; print('== Alertmanager:', AMURL)
pw = base64.b64decode(k('get', 'secret', 'grafana', '-o', 'jsonpath={.data.admin-password}')).decode()
auth = 'Basic ' + base64.b64encode(f'admin:{pw}'.encode()).decode()
def api(path, body=None, method=None):
    req = urllib.request.Request(G + path, data=json.dumps(body).encode() if body is not None else None,
                                 method=method or ('POST' if body is not None else 'GET'), headers={'Authorization': auth, 'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=30) as r: return r.status, json.load(r)
    except urllib.error.HTTPError as e: return e.code, json.loads(e.read() or b'{}')
code, _ = api('/api/datasources/uid/cabi-alertmanager-infinity')
if code != 200: sys.exit('Data source cabi-alertmanager-infinity missing - run setup-noc.py first')
code, folders = api('/api/folders?limit=1000')
f = [x for x in folders if x['title'] == '9. SOC']
if f: fuid = f[0]['uid']
else:
    code, r = api('/api/folders', {'uid': 'cabi-soc-folder', 'title': '9. SOC'}); fuid = r.get('uid'); print('== Folder 9. SOC created:', code)
d = json.load(open(os.path.join(HERE, 'soc-dashboard.json')))
txt = json.dumps(d).replace('http://prom-stack-kube-prometheus-alertmanager.monitoring.svc:9093', AMURL); d = json.loads(txt)
d['id'] = None
code, r = api('/api/dashboards/db', {'dashboard': d, 'folderUid': fuid, 'overwrite': True, 'message': 'setup-soc.py'})
print('== Dashboard:', code, r.get('status', r.get('message')), G + r.get('url', ''))
print('Restrict folder "9. SOC" to the Security team with grafana-organise.sh.')

#!/usr/bin/env python3
"""Installs the NOC dashboard (uid cabi-noc) on the on-prem Grafana. Run on kubernetes-master-01 from a folder holding
   cabi-noc-rules.yaml and noc-dashboard.json:   python3 setup-noc.py
Does: applies the cabi-noc recording rules; adds an Infinity data source 'Alertmanager (Infinity)' pointing at the in-cluster
Alertmanager (read-only API); creates folder '8. NOC'; imports the dashboard. Uses the local Grafana admin (password read from the
Kubernetes secret, never printed). Safe to re-run."""
import base64, json, os, subprocess, sys, urllib.request, urllib.error
HERE = os.path.dirname(os.path.abspath(__file__)); NS = 'monitoring'
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/')
def k(*a): return subprocess.check_output(['kubectl', '-n', NS, *a]).decode()
print('== Recording rules'); print(' ', subprocess.check_output(['kubectl', 'apply', '-f', os.path.join(HERE, 'cabi-noc-rules.yaml')]).decode().strip())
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
ds = {'name': 'Alertmanager (Infinity)', 'uid': 'cabi-alertmanager-infinity', 'type': 'yesoreyeram-infinity-datasource', 'access': 'proxy',
      'jsonData': {'allowedHosts': [AMURL]}}
code, _ = api('/api/datasources/uid/cabi-alertmanager-infinity')
code, r = api('/api/datasources/uid/cabi-alertmanager-infinity', ds, 'PUT') if code == 200 else api('/api/datasources', ds)
print('== Data source:', code, r.get('message', ''))
code, folders = api('/api/folders?limit=1000')
f = [x for x in folders if x['title'] == '8. NOC']
if f: fuid = f[0]['uid']
else:
    code, r = api('/api/folders', {'uid': 'cabi-noc-folder', 'title': '8. NOC'}); fuid = r.get('uid'); print('== Folder 8. NOC created:', code)
d = json.load(open(os.path.join(HERE, 'noc-dashboard.json')))
txt = json.dumps(d).replace('http://prom-stack-kube-prometheus-alertmanager.monitoring.svc:9093', AMURL); d = json.loads(txt)
d['id'] = None
code, r = api('/api/dashboards/db', {'dashboard': d, 'folderUid': fuid, 'overwrite': True, 'message': 'setup-noc.py'})
print('== Dashboard:', code, r.get('status', r.get('message')), G + r.get('url', ''))
print('Kiosk / wall screen: add ?kiosk to the link. Give the NOC team access to folder "8. NOC" with grafana-organise.sh.')

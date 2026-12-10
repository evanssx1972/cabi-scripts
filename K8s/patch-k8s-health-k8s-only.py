#!/usr/bin/env python3
"""Kubernetes Health dashboard (cabi-k8s-health): count only Kubernetes problems.
The alert and scrape-target tiles counted EVERYTHING Prometheus watches (Windows servers, Veeam, FortiGate, AD, security feeds...),
so non-Kubernetes alerts turned the dashboard red. This limits them to Kubernetes:
  - Scrape targets down      -> only in-cluster targets (up{namespace!=""}); Windows servers, AD etc. are left out
  - Critical / Warning alerts, the overall "Kubernetes Health" tile, the "Firing alerts" table and the alert annotations
                             -> only Kubernetes / AKS alerts (by alert name, see K8S and NOT_K8S below)
Backs up the dashboard first; safe to re-run (already-changed queries are left alone).
   python3 patch-k8s-health-k8s-only.py            show what would change
   python3 patch-k8s-health-k8s-only.py --apply    back up and save"""
import base64, json, os, subprocess, sys, time, urllib.request, urllib.error
UID = 'cabi-k8s-health'
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/')
# Alert names that belong to Kubernetes (kube-prometheus-stack rules + CABI's own cluster rules) ...
K8S = ('(?i)(Kube|Kubernetes|Node|Etcd|Prometheus|Alertmanager|TargetDown|CPUThrottling|ConfigReloader|Longhorn|CertManager|Cert|'
       'Website|Site|Nginx|HealthScript|BuildAgent|Rabbit|App|Volume|PersistentVolume|Pvc|Capacity|Calico|CoreDNS|MetalLB|Aks|Pod|Container|Deployment).*')
# ... and prefixes that are never Kubernetes, in case one of the patterns above also matches them
NOT_K8S = ('(?i)(Windows|Veeam|Wug|UptimeRobot|VMware|Ms|Faz|FortiClient|FortiGate|FortiSwitch|Ems|TrendVisionOne|Esg|Login|FailedLogin|'
           'Heimdal|Laptop|ServerEstate|Nessus|Freshservice|Workplan|Aws|AzureCost|Watchdog|InfoInhibitor).*')
F = f'alertname=~"{K8S}",alertname!~"{NOT_K8S}"'
REPL = [
    ('count(up == 0)', 'count(up{namespace!=""} == 0)'),
    ('ALERTS{alertstate="firing",severity="critical"}', 'ALERTS{alertstate="firing",severity="critical",' + F + '}'),
    ('ALERTS{alertstate="firing",severity="warning"}', 'ALERTS{alertstate="firing",severity="warning",' + F + '}'),
    ('ALERTS{alertstate="firing",alertname!~"Watchdog|InfoInhibitor",severity!="info",', 'ALERTS{alertstate="firing",severity!="info",' + F + ','),
]
DESC = {'Scrape targets down': 'Kubernetes scrape targets (in-cluster) that cannot be scraped. Windows servers, AD and other non-cluster targets are on their own dashboards.',
        'Critical alerts firing': 'Kubernetes / AKS alerts with severity=critical currently firing. Other systems (Windows, Veeam, network, security) are on the NOC and their own dashboards. Click the number to see the list.',
        'Warning alerts firing': 'Kubernetes / AKS alerts with severity=warning currently firing. Other systems are on the NOC and their own dashboards. Click the number to see the list.',
        'Firing alerts': 'Kubernetes / AKS alerts currently firing (info alerts hidden). Cluster-wide alerts with no namespace are always shown. Click a namespace to filter the dashboard to it.'}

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
d = r['dashboard']; changes = []
def fix(obj, where):
    e = obj.get('expr', '')
    if F in e: return
    new = e
    for a, b in REPL: new = new.replace(a, b)
    if new != e: obj['expr'] = new; changes.append(where)
def walk(panels):
    for p in panels:
        for t in p.get('targets', []): fix(t, f"panel '{p.get('title')}'")
        if p.get('title') in DESC and p.get('description') != DESC[p['title']]: p['description'] = DESC[p['title']]
        if p.get('title') == 'Kubernetes Health' and 'Kubernetes / AKS alerts' not in p.get('description', ''):
            p['description'] = (p.get('description', '') + ' Only Kubernetes / AKS alerts and in-cluster scrape targets are counted.').strip()
        walk(p.get('panels', []))
walk(d['panels'])
for a in d.get('annotations', {}).get('list', []): fix(a, f"annotation '{a.get('name')}'")
print('\n'.join(f'  changed: {c}' for c in changes) or '  nothing to change (already done?)')
if '--apply' not in sys.argv or not changes:
    print('\nNothing saved.' + (' Run again with --apply to save.' if changes else '')); sys.exit(0)
bk = os.path.expanduser('~/grafana-guides/backup'); os.makedirs(bk, exist_ok=True)
json.dump(r, open(f"{bk}/{UID}-{time.strftime('%Y%m%d-%H%M')}.json", 'w'))
code, res = api('/api/dashboards/db', {'dashboard': d, 'folderUid': r['meta'].get('folderUid', ''), 'overwrite': False, 'message': 'Count only Kubernetes alerts and scrape targets'})
print(f'{UID}: {code} {res.get("status", res.get("message"))}')

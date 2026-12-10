#!/usr/bin/env python3
"""AKS Cost dashboard (cabi-aks-cost): monthly chart -> 12 months, notes that costs are amortized (reservations spread over the
VMs that use them), and adds a 'Reserved instance check' chart (actual vs amortized per month) at the bottom. Safe to re-run.
Backs up the dashboard first.   python3 patch-aks-cost-12m.py"""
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
d = r['dashboard']; P = d['panels']; ch = []
allp = [p for t in P for p in [t] + (t.get('panels') or [])]
for p in allp:
    if p.get('title', '').startswith('Monthly cost (last'):
        p['title'] = 'Monthly cost (last 12 months)'
        p['description'] = ('Cost per calendar month, amortized: reservations (the AKS node reserved instance, about £600/month) are spread over '
                            'the VMs that use them, so each month shows its real share. The current month is partial.')
        ch.append('monthly chart -> 12 months')
DS = {'type': 'prometheus', 'uid': '${datasource}'}
RI_ID = 1401
P[:] = [p for p in P if p.get('id') != RI_ID]
bottom = max(p['gridPos']['y'] + p['gridPos']['h'] for p in P)
P.append({'id': RI_ID, 'type': 'barchart', 'title': 'Reserved instance check - actual vs amortized (whole subscription)', 'datasource': DS,
  'gridPos': {'x': 0, 'y': bottom, 'w': 24, 'h': 9},
  'description': ('Actual = cash billed: the reservation is a separate charge and the covered VMs cost almost nothing. Amortized = the reservation '
                  'spread over the VMs that use it - what this dashboard now reports. Over a year the two totals match; month by month amortized '
                  'is the fair view. A big gap in one month = an up-front reservation purchase or refund.'),
  'targets': [{'refId': 'A', 'datasource': DS, 'expr': 'sum by (month) (azure_cost_monthly_basis_gbp{basis="actual"})', 'instant': True, 'format': 'table'},
              {'refId': 'B', 'datasource': DS, 'expr': 'sum by (month) (azure_cost_monthly_basis_gbp{basis="amortized"})', 'instant': True, 'format': 'table'}],
  'transformations': [{'id': 'merge', 'options': {}},
                      {'id': 'organize', 'options': {'excludeByName': {'Time': True}, 'renameByName': {'month': 'Month', 'Value #A': 'Actual (billed)', 'Value #B': 'Amortized (reservation spread)'}}},
                      {'id': 'sortBy', 'options': {'sort': [{'field': 'Month'}]}}],
  'fieldConfig': {'defaults': {'unit': 'currencyGBP', 'decimals': 0, 'min': 0, 'color': {'mode': 'palette-classic'}}, 'overrides': []},
  'options': {'xField': 'Month', 'orientation': 'vertical', 'groupWidth': 0.7, 'barWidth': 0.9, 'showValue': 'auto', 'stacking': 'none',
              'legend': {'displayMode': 'list', 'placement': 'bottom', 'showLegend': True}, 'tooltip': {'mode': 'multi'}}})
ch.append('reserved instance check chart')
code, res = api('/api/dashboards/db', {'dashboard': d, 'folderUid': r['meta'].get('folderUid', ''), 'overwrite': False,
                                      'message': '12-month view, amortized costs, reserved instance check'})
print(f'{UID}: {code} {res.get("status", res.get("message"))} - ' + ', '.join(ch))

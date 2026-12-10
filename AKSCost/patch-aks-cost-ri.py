#!/usr/bin/env python3
"""AKS Cost dashboard (cabi-aks-cost): adds two sections under the top tiles - 'Year view (financial year Jan-Dec)' and
'Reserved instance' - and shifts the rest down. Reserved instance figures come from aks-cost-metrics.sh (billed outside the
subscription, so added from its config). Backs up first. Safe to re-run (replaces its own panels, ids 1501-1560).
   python3 patch-aks-cost-ri.py"""
import base64, json, os, subprocess, sys, time, urllib.request, urllib.error
UID = 'cabi-aks-cost'; LO, HI = 1501, 1560
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/')
pw = base64.b64decode(subprocess.check_output(['kubectl', '-n', 'monitoring', 'get', 'secret', 'grafana', '-o', 'jsonpath={.data.admin-password}'])).decode()
auth = 'Basic ' + base64.b64encode(f'admin:{pw}'.encode()).decode()
def api(path, body=None):
    req = urllib.request.Request(G + path, data=json.dumps(body).encode() if body is not None else None, method='POST' if body is not None else 'GET',
                                 headers={'Authorization': auth, 'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=60) as r: return r.status, json.load(r)
    except urllib.error.HTTPError as e: return e.code, json.loads(e.read() or b'{}')
DS = {'type': 'prometheus', 'uid': '${datasource}'}
n = [LO]
def nid(): n[0] += 1; return n[0] - 1
def stat(title, expr, x, y, w, desc, unit='prefix:£', dec=0, color='blue', steps=None, nov='-'):
    return {'id': nid(), 'type': 'stat', 'title': title, 'description': desc, 'datasource': DS, 'gridPos': {'x': x, 'y': y, 'w': w, 'h': 4},
            'targets': [{'refId': 'A', 'datasource': DS, 'expr': expr, 'instant': True}],
            'fieldConfig': {'defaults': {'unit': unit, 'decimals': dec, 'noValue': nov, 'color': {'mode': 'thresholds'},
                            'thresholds': {'mode': 'absolute', 'steps': steps or [{'color': color, 'value': None}]}}, 'overrides': []},
            'options': {'colorMode': 'value', 'graphMode': 'none', 'textMode': 'value', 'justifyMode': 'center', 'reduceOptions': {'calcs': ['lastNotNull'], 'fields': '', 'values': False}}}
def row(title, y): return {'id': nid(), 'type': 'row', 'title': title, 'collapsed': False, 'gridPos': {'x': 0, 'y': y, 'w': 24, 'h': 1}, 'panels': []}
RG = 'rg=~"$rg"'
Y = lambda y: f'sum(azure_cost_year_monthly_gbp{{year="{y}",{RG}}})'
RI = lambda y, st='paid': f'(sum(azure_reservation_payment_gbp{{year="{y}",status=~"{st}"}}) or vector(0))'
LY, TY = time.strftime('%Y', time.gmtime(time.time() - 365 * 86400)), time.strftime('%Y')
FC = f'({Y(TY)} + {RI(TY)} + (max(azure_cost_year_forecast_rest_gbp{{year="{TY}"}}) or vector(0)) + {RI(TY, "due")})'
MONTHS = [{'type': 'value', 'options': {f'{i:02d}': {'text': m, 'index': i} for i, m in enumerate(['Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec'], 1)}}]
y = 0
P = [row(f'Year view - financial year (Jan-Dec): {LY} vs {TY}', y)]; y += 1
P += [stat(f'{LY} full year', f'{Y(LY)} + {RI(LY)}', 0, y, 4, f'Total cost for {LY} (selected resource groups), including any reserved-instance payments made in {LY}.'),
      stat(f'{TY} so far', f'{Y(TY)} + {RI(TY)}', 4, y, 4, f'Cost from 1 Jan {TY} to today, including the reserved-instance payments made so far (billed outside the subscription).'),
      stat(f'{TY} forecast', FC, 8, y, 4, f'{TY} so far + the rest of the year at the last 30 days\' daily rate + reserved-instance payments still due in {TY}.'),
      stat(f'Change vs {LY}', f'({FC} - ({Y(LY)} + {RI(LY)})) / ({Y(LY)} + {RI(LY)})', 12, y, 4, f'{TY} forecast compared with {LY}. Green = cheaper.', unit='percentunit', dec=1,
           steps=[{'color': 'green', 'value': None}, {'color': 'orange', 'value': 0.0001}, {'color': 'red', 'value': 0.1}]),
      stat(f'Reserved instance in {TY}', f'{RI(TY, "paid|due")}', 16, y, 4, f'Reserved-instance payments for {TY} (paid and still due). Not in Azure\'s subscription figures - added here.'),
      stat(f'RI saving in {TY}', f'max(azure_reservation_saving_monthly_gbp) * count(azure_reservation_payment_gbp{{year="{TY}"}})', 20, y, 4,
           f'Estimated saving in {TY}: monthly saving x reserved-instance months in {TY}.', color='green')]; y += 4
P.append({'id': nid(), 'type': 'barchart', 'title': f'Cost by month - {LY} vs {TY} (including reserved instance)', 'datasource': DS, 'gridPos': {'x': 0, 'y': y, 'w': 16, 'h': 9},
  'description': f'Each month of {LY} against the same month of {TY}. Both include reserved-instance payments. {TY} stops at the current (partial) month.',
  'targets': [{'refId': 'A', 'datasource': DS, 'format': 'table', 'instant': True,
               'expr': f'label_replace(sum by (month) (azure_cost_year_monthly_gbp{{year="{LY}",{RG}}} or azure_reservation_payment_gbp{{year="{LY}",status="paid"}}), "m", "$1", "month", "[0-9]+-([0-9]+)")'},
              {'refId': 'B', 'datasource': DS, 'format': 'table', 'instant': True,
               'expr': f'label_replace(sum by (month) (azure_cost_year_monthly_gbp{{year="{TY}",{RG}}} or azure_reservation_payment_gbp{{year="{TY}",status="paid"}}), "m", "$1", "month", "[0-9]+-([0-9]+)")'}],
  'transformations': [{'id': 'merge', 'options': {}}, {'id': 'groupBy', 'options': {'fields': {'m': {'operation': 'groupby', 'aggregations': []},
                        'Value #A': {'operation': 'aggregate', 'aggregations': ['sum']}, 'Value #B': {'operation': 'aggregate', 'aggregations': ['sum']}}}},
                      {'id': 'organize', 'options': {'renameByName': {'m': 'Month', 'Value #A (sum)': LY, 'Value #B (sum)': TY}}}, {'id': 'filterFieldsByName', 'options': {'include': {'names': ['Month', LY, TY]}}}, {'id': 'sortBy', 'options': {'sort': [{'field': 'Month'}]}}],
  'fieldConfig': {'defaults': {'unit': 'currencyGBP', 'decimals': 0, 'min': 0, 'color': {'mode': 'palette-classic'}, 'mappings': MONTHS},
                  'overrides': [{'matcher': {'id': 'byRegexp', 'options': f'^(?!({LY}|{TY})$).*'},
                                 'properties': [{'id': 'custom.hideFrom', 'value': {'legend': True, 'tooltip': True, 'viz': False}}]}]},
  'options': {'xField': 'Month', 'orientation': 'vertical', 'groupWidth': 0.7, 'barWidth': 0.9, 'showValue': 'never', 'stacking': 'none',
              'legend': {'displayMode': 'list', 'placement': 'bottom', 'showLegend': True}, 'tooltip': {'mode': 'multi'}}})
P.append({'id': nid(), 'type': 'table', 'title': f'By service - {LY} vs {TY} so far', 'datasource': DS, 'gridPos': {'x': 16, 'y': y, 'w': 8, 'h': 9},
  'description': 'Where the money goes, per Azure service. The reserved instance is not an Azure service line here - see the section below.',
  'targets': [{'refId': 'A', 'datasource': DS, 'format': 'table', 'instant': True, 'expr': f'sum by (service) (azure_cost_year_monthly_gbp{{year="{LY}",{RG}}})'},
              {'refId': 'B', 'datasource': DS, 'format': 'table', 'instant': True, 'expr': f'sum by (service) (azure_cost_year_monthly_gbp{{year="{TY}",{RG}}})'}],
  'transformations': [{'id': 'merge', 'options': {}}, {'id': 'organize', 'options': {'excludeByName': {'Time': True}, 'renameByName': {'service': 'Service', 'Value #A': LY, 'Value #B': f'{TY} so far'}}}],
  'options': {'showHeader': True, 'cellHeight': 'sm', 'sortBy': [{'displayName': LY, 'desc': True}], 'footer': {'show': True, 'reducer': ['sum'], 'fields': ''}},
  'fieldConfig': {'defaults': {'unit': 'currencyGBP', 'decimals': 0, 'noValue': '-', 'custom': {'align': 'auto'}}, 'overrides': []}}); y += 9
P.append(row('Reserved instance - 3 x Standard_DC4ds_v3, UK South (AKS nodes)', y)); y += 1
P += [stat('Monthly payment', 'max(azure_reservation_monthly_gbp)', 0, y, 4, 'Reserved-instance payment, taken on the 24th of each month. Billed outside the WIRE Project subscription, so Azure\'s cost figures do not include it.', dec=2),
      stat('Started', 'max(azure_reservation_start_timestamp) * 1000', 4, y, 4, 'First payment / start of the 3-year term.', unit='time:D MMM YYYY'),
      stat('Term left', '(max(azure_reservation_end_timestamp) - time()) / 86400', 8, y, 4, 'Days until the reservation ends (24 Jun 2029). Decide on renewal a few months before.', unit='suffix: days',
           steps=[{'color': 'red', 'value': None}, {'color': 'orange', 'value': 90}, {'color': 'blue', 'value': 180}]),
      stat('Paid to date', 'max(azure_reservation_paid_to_date_gbp)', 12, y, 4, 'Reserved-instance payments made so far.', dec=2),
      stat('Saving per month', 'max(azure_reservation_saving_monthly_gbp)', 16, y, 4, 'Node VM cost in the 6 full months before the reservation, minus (node VM cost since + the reservation payment). Based on CABI\'s own bills.', color='green'),
      stat('Saving over the 3-year term', 'max(azure_reservation_saving_monthly_gbp) * 36', 20, y, 4, 'Saving per month x 36 months.', color='green')]; y += 4
P.append({'id': nid(), 'type': 'barchart', 'title': 'Monthly cost including the reserved instance (last 12 months)', 'datasource': DS, 'gridPos': {'x': 0, 'y': y, 'w': 24, 'h': 9},
  'description': 'Azure\'s monthly cost for the selected resource groups, with the reserved-instance payment stacked on top from June 2026. Before June the node VMs were pay-as-you-go and inside the Azure figure.',
  'targets': [{'refId': 'A', 'datasource': DS, 'format': 'table', 'instant': True, 'expr': f'sum by (month) (azure_cost_monthly_gbp{{{RG}}})'},
              {'refId': 'B', 'datasource': DS, 'format': 'table', 'instant': True, 'expr': 'sum by (month) (azure_reservation_payment_gbp{status="paid"})'}],
  'transformations': [{'id': 'merge', 'options': {}}, {'id': 'organize', 'options': {'excludeByName': {'Time': True}, 'renameByName': {'month': 'Month', 'Value #A': 'Azure (subscription)', 'Value #B': 'Reserved instance'}}},
                      {'id': 'sortBy', 'options': {'sort': [{'field': 'Month'}]}}],
  'fieldConfig': {'defaults': {'unit': 'currencyGBP', 'decimals': 0, 'min': 0, 'color': {'mode': 'palette-classic'}}, 'overrides': []},
  'options': {'xField': 'Month', 'orientation': 'vertical', 'stacking': 'normal', 'showValue': 'auto', 'groupWidth': 0.7, 'barWidth': 0.9,
              'legend': {'displayMode': 'list', 'placement': 'bottom', 'showLegend': True}, 'tooltip': {'mode': 'multi'}}}); y += 9
H = y
code, r = api(f'/api/dashboards/uid/{UID}')
if code != 200: sys.exit(f'{UID} not found (HTTP {code})')
bk = os.path.expanduser('~/grafana-guides/backup'); os.makedirs(bk, exist_ok=True)
json.dump(r, open(f"{bk}/{UID}-{time.strftime('%Y%m%d-%H%M')}.json", 'w'))
d = r['dashboard']
old = [p for p in d['panels'] if LO <= (p.get('id') or 0) <= HI]
keep = [p for p in d['panels'] if p not in old]
ds = next((p['datasource'] for p in keep if isinstance(p.get('datasource'), dict) and p['datasource'].get('type') == 'prometheus'), None)
if ds:   # use the same Prometheus data source as the existing panels
    for p in P:
        if 'datasource' in p: p['datasource'] = ds
        for t in p.get('targets', []): t['datasource'] = ds
top = [p for p in keep if p.get('type') != 'row' and p['gridPos']['y'] <= 1 and p['gridPos']['h'] <= 6]   # the top tile row
y0 = min(p['gridPos']['y'] for p in old) if old else max([p['gridPos']['y'] + p['gridPos']['h'] for p in top] + [0])
shift = H - (max(p['gridPos']['y'] + p['gridPos']['h'] for p in old) - y0 if old else 0)   # re-run: only adjust by any size change
for p in keep:
    if p['gridPos']['y'] >= y0: p['gridPos']['y'] += shift
for p in P: p['gridPos']['y'] += y0
d['panels'] = sorted(keep + P, key=lambda p: (p['gridPos']['y'], p['gridPos']['x']))
code, res = api('/api/dashboards/db', {'dashboard': d, 'folderUid': r['meta'].get('folderUid', ''), 'overwrite': False, 'message': 'Year view and reserved instance sections'})
print(f'{UID}: {code} {res.get("status", res.get("message"))} - {len(P)} panels added under the top tiles')

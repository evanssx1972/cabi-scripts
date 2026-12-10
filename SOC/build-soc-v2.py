#!/usr/bin/env python3
"""Builds "SOC v2" (uid cabi-soc-v2) from the live SOC dashboard, in Grafana's new dashboard format:
  one TAB per SOC section, and inside each tab
    Summary - the number tiles, auto grid, up to 8 across, short
    Details - every table / chart, auto grid with 1 column = full width, one under another
The panels themselves (queries, colours, links) are taken unchanged from the source dashboard, so after the SOC builder
changes: re-import the SOC as usual, then run this again.  The source is not modified; SOC v2 is overwritten.
  source ~/.config/cabi/grafana.env
  python3 build-soc-v2.py                      dry run: shows the tabs / rows it would build, writes ~/soc-v2.json
  python3 build-soc-v2.py --apply              create / update SOC v2
  python3 build-soc-v2.py --src <uid>          build from another dashboard (default cabi-soc; also works from a copy that already has tabs)
Options: --cols 8 (tiles per row)  --table-height 320 (px per table/chart)"""
import copy, json, os, sys, ssl, urllib.request, urllib.error
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/'); TOK = os.environ.get('GRAFANA_TOKEN')
if not TOK: sys.exit('GRAFANA_TOKEN not set - run: source ~/.config/cabi/grafana.env')
arg = lambda k, d: sys.argv[sys.argv.index(k) + 1] if k in sys.argv else d
SRC, DST, NS = arg('--src', 'cabi-soc'), 'cabi-soc-v2', arg('--namespace', 'default')
COLS, TH = int(arg('--cols', 8)), int(arg('--table-height', 320))
TILES = {'stat', 'gauge', 'grafana-polystat-panel'}           # go in Summary; everything else in Details

def api(method, path, body=None):
    req = urllib.request.Request(G + path, json.dumps(body).encode() if body is not None else None, method=method,
                                 headers={'Authorization': f'Bearer {TOK}', 'Content-Type': 'application/json', 'Accept': 'application/json'})
    try: return json.load(urllib.request.urlopen(req, context=ssl.create_default_context(), timeout=60))
    except urllib.error.HTTPError as e:
        e.body = e.read().decode(errors='replace'); raise

# ---- which v2 API version this Grafana serves
grp = api('GET', '/apis/dashboard.grafana.app')
vers = [v['version'] for v in grp.get('versions', [])]
VER = next((v for v in ('v2beta1', 'v2alpha1', 'v2') if v in vers), None)
if not VER: sys.exit(f'No v2 dashboard API on this Grafana (versions: {vers})')
BASE = f'/apis/dashboard.grafana.app/{VER}/namespaces/{NS}/dashboards'

# ---- read the source in v2 format (Grafana converts a classic dashboard on the fly)
try: src = api('GET', f'{BASE}/{SRC}')
except urllib.error.HTTPError as e: sys.exit(f'Could not read {SRC} as {VER}: HTTP {e.code} {e.body[:300]}')
conv = (src.get('status') or {}).get('conversion') or {}
if conv.get('failed'): sys.exit(f'Grafana could not convert {SRC} to {VER}: {conv.get("error")}\nTry --src with the uid of your "SOC V2 Test" copy.')
spec = src['spec']; EL = spec.get('elements', {})
json.dump(src, open(os.path.expanduser('~/soc-v2-source.json'), 'w'), indent=2)

def refs(node):                                              # every panel name under a layout, in order
    out = []
    if isinstance(node, dict):
        if node.get('kind') == 'ElementReference' and node.get('name'): return [node['name']]
        for v in node.values(): out += refs(v)
    elif isinstance(node, list):
        for v in node: out += refs(v)
    return out
def viz(name):
    vc = (EL.get(name, {}).get('spec') or {}).get('vizConfig') or {}
    return vc.get('group') if vc.get('kind') == 'VizConfig' else vc.get('kind')
def is_header(name):                                         # the old "CABI SOC - read me" text block: tabs replace it
    vc = (EL.get(name, {}).get('spec') or {}).get('vizConfig') or {}
    return viz(name) == 'text' and 'CABI SOC' in json.dumps(vc)

# ---- sections: tabs if the source has them, else its rows, else one tab
L = spec['layout']; k = L.get('kind')
if k == 'TabsLayout':   sections = [(t['spec'].get('title', 'Tab'), refs(t['spec'].get('layout'))) for t in L['spec']['tabs']]
elif k == 'RowsLayout': sections = [(r['spec'].get('title', 'Section'), refs(r['spec'].get('layout'))) for r in L['spec']['rows']]
else:                   sections = [('SOC', refs(L))]
loose = [n for n in refs(L) if not any(n in s for _, s in sections)]
if loose: sections.insert(0, ('Overview', loose))

def item(n): return {"kind": "AutoGridLayoutItem", "spec": {"element": {"kind": "ElementReference", "name": n}}}
def row(title, names, cols, hmode, h=None):
    g = {"maxColumnCount": cols, "columnWidthMode": "narrow" if cols > 1 else "standard", "rowHeightMode": hmode, "fillScreen": False,
         "items": [item(n) for n in names]}
    if h: g["rowHeight"] = h
    return {"kind": "RowsLayoutRow", "spec": {"title": title, "collapse": False, "layout": {"kind": "AutoGridLayout", "spec": g}}}
SHORT = {"alerts": "Alerts", "identity": "Identity", "internet": "Exposure", "endpoints": "Endpoints", "vulnerabilities": "Vulnerabilities",
         "patching": "Patching & CE", "email": "Email & apps", "changes": "Changes & feeds"}
def short(t):                                                # "1. Alerts and incidents - work these first" -> "Alerts"
    base = t.split(" - ")[0].split(". ", 1)[-1].strip()
    return next((v for k, v in SHORT.items() if base.lower().startswith(k)), base)
tabs, used = [], set()
print(f'API {VER}; source {SRC} ({k}); {len(EL)} panels')
for title, names in sections:
    names = [n for n in names if n in EL and not is_header(n) and n not in used]; used |= set(names)
    if not names: print(f'  (skipped empty section "{title}")'); continue
    tiles = [n for n in names if viz(n) in TILES]; rest = [n for n in names if viz(n) not in TILES]
    rows = ([row('Summary', tiles, COLS, 'short')] if tiles else []) + ([row('Details', rest, 1, 'custom', TH)] if rest else [])
    tabs.append({"kind": "TabsLayoutTab", "spec": {"title": short(title), "layout": {"kind": "RowsLayout", "spec": {"rows": rows}}}})
    print(f'  tab "{short(title)}": {len(tiles)} tiles, {len(rest)} full-width tables/charts')

new = copy.deepcopy(spec)
new['title'] = 'SOC v2 - security operations'; new['layout'] = {"kind": "TabsLayout", "spec": {"tabs": tabs}}
new['elements'] = {n: v for n, v in EL.items() if n in used}
new['tags'] = sorted(set((new.get('tags') or []) + ['soc', 'security', 'cabi', 'v2']))
meta = {"name": DST, "annotations": {}}
fold = (src.get('metadata', {}).get('annotations') or {}).get('grafana.app/folder')
if fold: meta['annotations']['grafana.app/folder'] = fold
doc = {"apiVersion": f"dashboard.grafana.app/{VER}", "kind": "Dashboard", "metadata": meta, "spec": new}
json.dump(doc, open(os.path.expanduser('~/soc-v2.json'), 'w'), indent=2)
if '--apply' not in sys.argv: print('Dry run - wrote ~/soc-v2.json. Add --apply to create / update SOC v2.'); sys.exit()

try:
    cur = api('GET', f'{BASE}/{DST}'); doc['metadata']['resourceVersion'] = cur['metadata']['resourceVersion']
    r = api('PUT', f'{BASE}/{DST}', doc); what = 'Updated'
except urllib.error.HTTPError as e:
    if e.code != 404: sys.exit(f'HTTP {e.code}: {e.body[:400]}')
    try: r = api('POST', BASE, doc); what = 'Created'
    except urllib.error.HTTPError as e2: sys.exit(f'Create failed HTTP {e2.code}: {e2.body[:600]}')
print(f'{what}: {G}/d/{DST}')

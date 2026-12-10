#!/usr/bin/env python3
"""Builds ONE security dashboard ("SOC", uid cabi-soc-v2) with every security dashboard as a tab:
  Overview          the SOC itself - its 8 sections as sub-tabs (tiles on top, tables full width)
  Microsoft, Trend, FortiClient, FortiAnalyzer, Nessus, KEV, Failed logins, ...   one tab per security dashboard, layout kept as it is
Reads everything live from Grafana and changes none of the source dashboards (delete those yourself once happy).
Panel links between them ("Show details", tile clicks, viewPanel=...) are rewritten to open the right tab of the new dashboard.
  set -a; source ~/.config/cabi/grafana.env; set +a
  python3 build-security-hub.py                      dry run: which dashboards become which tab (writes ~/security-hub.json)
  python3 build-security-hub.py --apply              create / update the SOC hub
  --exclude cabi-security-map,cabi-kev               leave dashboards out      --only cabi-ms-security,cabi-tv1   just these
  --tag security                                     which dashboards to pick up (default: tag "security")
  --flat-overview                                    Overview as rows instead of sub-tabs (if Grafana refuses tabs inside tabs)
  --cols 8 --table-height 320                        Overview tiles per row / height of its tables"""
import copy, json, os, re, sys, ssl, urllib.request, urllib.error, urllib.parse
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/'); TOK = os.environ.get('GRAFANA_TOKEN')
if not TOK: sys.exit('GRAFANA_TOKEN not set - run: set -a; source ~/.config/cabi/grafana.env; set +a')
arg = lambda k, d: sys.argv[sys.argv.index(k) + 1] if k in sys.argv else d
DST, SOC, NS, TAG = 'cabi-soc-v2', arg('--soc', 'cabi-soc'), arg('--namespace', 'default'), arg('--tag', 'security')
COLS, TH, FLAT = int(arg('--cols', 8)), int(arg('--table-height', 320)), '--flat-overview' in sys.argv
EXCL = set(filter(None, arg('--exclude', '').split(','))) | {SOC, DST}
ONLY = set(filter(None, arg('--only', '').split(',')))
TILES = {'stat', 'gauge', 'grafana-polystat-panel'}
NAMES = {'cabi-ms-security': 'Microsoft', 'cabi-tv1': 'Trend', 'cabi-forticlient': 'FortiClient', 'cabi-fortianalyzer': 'FortiAnalyzer',
         'cabi-nessus': 'Nessus', 'cabi-kev': 'KEV', 'cabi-failed-logins': 'Failed logins', 'cabi-email-security': 'Email security',
         'cabi-cyber-essentials': 'Cyber Essentials', 'cabi-entra-credentials': 'Entra credentials', 'cabi-heimdal': 'Heimdal',
         'cabi-security-map': 'Security map'}
SHORT = {"alerts": "Alerts", "identity": "Identity", "internet": "Exposure", "endpoints": "Endpoints", "vulnerabilities": "Vulnerabilities",
         "patching": "Patching & CE", "email": "Email & apps", "changes": "Changes & feeds"}

def api(method, path, body=None):
    req = urllib.request.Request(G + path, json.dumps(body).encode() if body is not None else None, method=method,
                                 headers={'Authorization': f'Bearer {TOK}', 'Content-Type': 'application/json', 'Accept': 'application/json'})
    try: return json.load(urllib.request.urlopen(req, context=ssl.create_default_context(), timeout=90))
    except urllib.error.HTTPError as e: e.body = e.read().decode(errors='replace'); raise
VER = next((v for v in ('v2beta1', 'v2alpha1', 'v2') if v in [x['version'] for x in api('GET', '/apis/dashboard.grafana.app').get('versions', [])]), None)
if not VER: sys.exit('No v2 dashboard API on this Grafana')
BASE = f'/apis/dashboard.grafana.app/{VER}/namespaces/{NS}/dashboards'
def get_v2(uid):
    d = api('GET', f'{BASE}/{uid}'); c = (d.get('status') or {}).get('conversion') or {}
    if c.get('failed'): raise RuntimeError(c.get('error') or 'conversion failed')
    return d
slug = lambda t: re.sub(r'-+', '-', re.sub(r'[^a-z0-9]+', '-', t.lower())).strip('-')
def short(t):
    base = t.split(' - ')[0].split('. ', 1)[-1].strip()
    return next((v for k, v in SHORT.items() if base.lower().startswith(k)), base)
def refs(node):
    out = []
    if isinstance(node, dict):
        if node.get('kind') == 'ElementReference' and node.get('name'): return [node['name']]
        for v in node.values(): out += refs(v)
    elif isinstance(node, list):
        for v in node: out += refs(v)
    return out
def rename_refs(node, m):
    if isinstance(node, dict):
        if node.get('kind') == 'ElementReference' and node.get('name') in m: node['name'] = m[node['name']]
        for v in node.values(): rename_refs(v, m)
    elif isinstance(node, list):
        for v in node: rename_refs(v, m)

# ---- which dashboards
found = api('GET', '/api/search?' + urllib.parse.urlencode({'tag': TAG, 'type': 'dash-db', 'limit': 500}))
srcs = [(h['uid'], h['title']) for h in found if h['uid'] not in EXCL and (not ONLY or h['uid'] in ONLY)
        and 'v2' not in (h.get('tags') or []) and not h['title'].lower().startswith('soc')]
order = list(NAMES); srcs.sort(key=lambda x: (order.index(x[0]) if x[0] in order else 99, x[1]))
print(f'API {VER}. Overview = {SOC}; tabs from {len(srcs)} dashboards tagged "{TAG}":')

# ---- load everything, give every panel a new unique id / key
soc = get_v2(SOC); S = copy.deepcopy(soc['spec'])
ELEMENTS, IDMAP, TABSLUG, VARS, ANN, LINKS = {}, {}, {}, {}, {}, []
nxt = [1]
def absorb(uid, spec):
    """re-key this dashboard's panels as panel-<new id>; returns its layout with references updated"""
    m, ids = {}, {}
    for key, el in spec.get('elements', {}).items():
        new = nxt[0]; nxt[0] += 1
        e = copy.deepcopy(el); old = (e.get('spec') or {}).get('id')
        if isinstance(e.get('spec'), dict): e['spec']['id'] = new
        ids[str(old)] = new; ids[key] = new; m[key] = f'panel-{new}'; ELEMENTS[f'panel-{new}'] = e
    IDMAP[uid] = ids; lay = copy.deepcopy(spec['layout']); rename_refs(lay, m)
    for v in spec.get('variables', []) or []:
        n = (v.get('spec') or {}).get('name')
        if n and n not in VARS: VARS[n] = v
        elif n and json.dumps(VARS[n].get('spec', {}).get('query', '')) != json.dumps(v.get('spec', {}).get('query', '')):
            print(f'    note: variable ${n} in {uid} differs from the one already used - keeping the first')
    for a in spec.get('annotations', []) or []:
        ANN.setdefault((a.get('spec') or {}).get('name', json.dumps(a)[:60]), a)
    return lay

soc_layout = absorb(SOC, S)
tool_tabs, skipped = [], []
for uid, title in srcs:
    try: d = get_v2(uid)
    except Exception as x: skipped.append(f'{uid} ({x})'); continue
    lay = absorb(uid, d['spec']); name = NAMES.get(uid, title)
    TABSLUG[uid] = slug(name)
    tool_tabs.append({"kind": "TabsLayoutTab", "spec": {"title": name, "layout": lay}})
    print(f'  tab "{name}"  <- {title} ({uid}, {len(d["spec"].get("elements", {}))} panels)')
for s in skipped: print('  SKIPPED', s)
TABSLUG[SOC] = 'overview'

# ---- Overview: SOC sections as sub-tabs (or rows), tiles on top, tables full width
EL = ELEMENTS
def viz(n):
    vc = (EL.get(n, {}).get('spec') or {}).get('vizConfig') or {}
    return vc.get('group') if vc.get('kind') == 'VizConfig' else vc.get('kind')
def is_header(n): return viz(n) == 'text' and 'CABI SOC' in json.dumps(EL.get(n, {}))
k = soc_layout.get('kind')
secs = ([(t['spec'].get('title', ''), refs(t['spec'].get('layout'))) for t in soc_layout['spec']['tabs']] if k == 'TabsLayout' else
        [(r['spec'].get('title', ''), refs(r['spec'].get('layout'))) for r in soc_layout['spec']['rows']] if k == 'RowsLayout' else [('SOC', refs(soc_layout))])
def grid(names, cols, hmode, h=None):
    g = {"maxColumnCount": cols, "columnWidthMode": "narrow" if cols > 1 else "standard", "rowHeightMode": hmode, "fillScreen": False,
         "items": [{"kind": "AutoGridLayoutItem", "spec": {"element": {"kind": "ElementReference", "name": n}}} for n in names]}
    if h: g["rowHeight"] = h
    return {"kind": "AutoGridLayout", "spec": g}
row = lambda t, lay: {"kind": "RowsLayoutRow", "spec": {"title": t, "collapse": False, "layout": lay}}
sub, flat, dropped = [], [], [n for _, ns in secs for n in ns if is_header(n)]
for t, ns in secs:
    ns = [n for n in ns if n in EL and not is_header(n)]
    if not ns: continue
    tiles = [n for n in ns if viz(n) in TILES]; rest = [n for n in ns if viz(n) not in TILES]
    rows = ([row('Summary', grid(tiles, COLS, 'short'))] if tiles else []) + ([row('Details', grid(rest, 1, 'custom', TH))] if rest else [])
    sub.append({"kind": "TabsLayoutTab", "spec": {"title": short(t), "layout": {"kind": "RowsLayout", "spec": {"rows": rows}}}})
    if tiles: flat.append(row(short(t), grid(tiles, COLS, 'short')))
    if rest: flat.append(row(f'{short(t)} - details', grid(rest, 1, 'custom', TH)))
for n in dropped: EL.pop(n, None)
overview = {"kind": "TabsLayoutTab", "spec": {"title": "Overview",
            "layout": {"kind": "RowsLayout", "spec": {"rows": flat}} if FLAT else {"kind": "TabsLayout", "spec": {"tabs": sub}}}}
print(f'  tab "Overview"  <- {SOC}: {len(sub)} sections as {"rows" if FLAT else "sub-tabs"}')

# ---- links to the old dashboards -> the matching tab here
NEWID = {u: f'/d/{DST}' for u in TABSLUG}
pat = re.compile(r'/d/(' + '|'.join(map(re.escape, TABSLUG)) + r')(?![A-Za-z0-9_-])(?:/[A-Za-z0-9_-]+)?(\?[^"\\\s)\]]*)?')
def relink(mo):
    uid, q = mo.group(1), (mo.group(2) or '')[1:]
    parts = [p for p in q.split('&') if p and not p.startswith('dtab=') and not p.startswith('orgId=')]
    out = []
    for p in parts:
        if p.startswith('viewPanel='):
            v = p.split('=', 1)[1]; v0 = v.removeprefix('panel-'); n = IDMAP.get(uid, {}).get(v0) or IDMAP.get(uid, {}).get(v)
            if n: out.append(f'viewPanel=panel-{n}')
        else: out.append(p)
    return f'/d/{DST}?' + '&'.join([f'dtab={TABSLUG[uid]}'] + out)
els = json.loads(pat.sub(relink, json.dumps(EL)))

new = copy.deepcopy(S)
new.update({"title": "SOC - security operations", "elements": els,
            "layout": {"kind": "TabsLayout", "spec": {"tabs": [overview] + tool_tabs}},
            "variables": list(VARS.values()), "annotations": list(ANN.values())})
new['links'] = [l for l in (S.get('links') or []) if not any(f'/d/{u}' in json.dumps(l) for u in TABSLUG)] + \
               [{"title": "Security dashboards (old)", "type": "dashboards", "tags": [TAG], "asDropdown": True, "icon": "external link"}]
new['tags'] = sorted(set((S.get('tags') or []) + ['soc', 'cabi', 'v2', 'hub']) - {TAG})   # not tagged "security", so a rerun doesn't pick itself up
meta = {"name": DST, "annotations": {}}
fold = (soc.get('metadata', {}).get('annotations') or {}).get('grafana.app/folder')
if fold: meta['annotations']['grafana.app/folder'] = fold
doc = {"apiVersion": f"dashboard.grafana.app/{VER}", "kind": "Dashboard", "metadata": meta, "spec": new}
json.dump(doc, open(os.path.expanduser('~/security-hub.json'), 'w'), indent=2)
print(f'{len(els)} panels in total, {len(VARS)} variables.')
if '--apply' not in sys.argv: print('Dry run - wrote ~/security-hub.json. Add --apply to create / update it.'); sys.exit()
try:
    cur = api('GET', f'{BASE}/{DST}'); doc['metadata']['resourceVersion'] = cur['metadata']['resourceVersion']
    api('PUT', f'{BASE}/{DST}', doc); what = 'Updated'
except urllib.error.HTTPError as e:
    if e.code != 404: sys.exit(f'HTTP {e.code}: {e.body[:800]}\n(if it mentions TabsLayout inside a tab, rerun with --flat-overview)')
    try: api('POST', BASE, doc); what = 'Created'
    except urllib.error.HTTPError as e2: sys.exit(f'Create failed HTTP {e2.code}: {e2.body[:800]}')
print(f'{what}: {G}/d/{DST}')

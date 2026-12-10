#!/usr/bin/env python3
"""Tidies font sizes on a live Grafana dashboard (default: Microsoft Security, uid cabi-ms-security).
Reads the dashboard from Grafana, so whatever is live now is what gets tidied (nothing is rebuilt from an old copy).
  - bar gauges : names 13 px, values 16 px, bars 20-28 px high (no more 40 px numbers), names on the left
                 + Defender product / severity names tidied ("microsoftDefenderForCloudApps" -> "Defender for Cloud Apps")
  - stat tiles : title 13 px, value 28 px (same on every tile)
  - tables     : small rows; timeseries legends left alone
Backs up the current version to ~/grafana-backup-<uid>-<time>.json first.
  source ~/.config/cabi/grafana.env
  python3 tidy-dashboard-fonts.py                  # dry run: lists what changes
  python3 tidy-dashboard-fonts.py --apply          # saves it (new dashboard version - roll back in Grafana > Versions)
  python3 tidy-dashboard-fonts.py --uid cabi-tv1 --apply   # any other dashboard"""
import json, os, sys, time, urllib.request, ssl
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/'); TOK = os.environ.get('GRAFANA_TOKEN')
if not TOK: sys.exit('GRAFANA_TOKEN not set - run: source ~/.config/cabi/grafana.env')
UID = sys.argv[sys.argv.index('--uid') + 1] if '--uid' in sys.argv else 'cabi-ms-security'
ctx = ssl.create_default_context()
def api(path, body=None):
    req = urllib.request.Request(G + path, json.dumps(body).encode() if body else None,
                                 headers={'Authorization': f'Bearer {TOK}', 'Content-Type': 'application/json'}, method='POST' if body else 'GET')
    return json.load(urllib.request.urlopen(req, context=ctx, timeout=60))
r = api(f'/api/dashboards/uid/{UID}'); d = r['dashboard']; folder = r['meta'].get('folderUid')
RENAMES = [{"id": "renameByRegex", "options": {"regex": rx, "renamePattern": to}} for rx, to in (
    ("^microsoftDefenderForCloudApps$", "Defender for Cloud Apps"), ("^microsoftDefenderForOffice365$", "Defender for Office 365"),
    ("^microsoftDefenderForEndpoint$", "Defender for Endpoint"), ("^microsoftDefenderForIdentity$", "Defender for Identity"),
    ("^microsoftDefenderForCloud$", "Defender for Cloud"), ("^microsoft365Defender$", "Defender XDR"), ("^microsoftDefenderFor(.+)$", "Defender for $1"),
    ("^(microsoftDataLossPrevention|dataLossPrevention)$", "Data Loss Prevention"), ("^microsoftEntraIdProtection|azureAdIdentityProtection$", "Entra ID Protection"),
    ("^unknownFutureValue$", "Other"), ("^high$", "High"), ("^medium$", "Medium"), ("^low$", "Low"), ("^informational$", "Info"))]
changes = []
def panels(ps):
    for p in ps:
        yield p
        yield from panels(p.get('panels') or [])
for p in panels(d.get('panels', [])):
    t, o, name = p.get('type'), p.setdefault('options', {}), p.get('title') or '(untitled)'
    if t == 'bargauge':
        o.update({"text": {"titleSize": 13, "valueSize": 16}, "sizing": "manual", "minVizHeight": 20, "maxVizHeight": 28,
                  "namePlacement": "left", "showUnfilled": True, "valueMode": "color"})
        tr = p.setdefault('transformations', [])
        if not any(x.get('id') == 'renameByRegex' and x['options'].get('regex', '').startswith('^') for x in tr):
            tr.extend(RENAMES)
        changes.append(f'bar gauge  {name}')
    elif t == 'stat':
        o['text'] = {"titleSize": 13, "valueSize": 28}; o['wideLayout'] = True
        changes.append(f'stat       {name}')
    elif t == 'table':
        o['cellHeight'] = 'sm'
print(f'{d["title"]} (uid {UID}): {len(changes)} panels resized'); print('  ' + '\n  '.join(changes))
if '--apply' not in sys.argv: print('Dry run - add --apply to save.'); sys.exit()
bk = os.path.expanduser(f'~/grafana-backup-{UID}-{time.strftime("%Y%m%d-%H%M")}.json'); json.dump(r, open(bk, 'w'), indent=2)
res = api('/api/dashboards/db', {"dashboard": d, "folderUid": folder, "overwrite": True, "message": "Tidy font sizes (bar gauges, stats)"})
json.dump(d, open(os.path.expanduser(f'~/{UID}-dashboard.json'), 'w'), indent=2)
print('Saved:', res.get('status'), G + res.get('url', ''), '| backup', bk)

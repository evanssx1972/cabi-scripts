#!/usr/bin/env python3
"""Adds a "Global administrators - failed sign-ins" section to the Failed logins dashboard (uid cabi-failed-logins, shown on the
SOC hub's Identity tab), copied from the Executive team section and pointed at login_admin_* (login-metrics.py, 16 Dec 2026).
  python3 add-admins-to-failed-logins.py      fetches the live dashboard, saves a backup, writes failed-logins-with-admins.json
Then:  ~/scripts/import-dashboard.sh failed-logins-with-admins.json "Archive"   and republish the SOC hub.
Safe to run twice (does nothing if the section is already there). Rollback: import the backup file it names."""
import copy, json, os, re, ssl, sys, time, urllib.request
ENV = os.path.expanduser('~/.config/cabi/grafana.env'); E = {}
for l in open(ENV):
    if '=' in l and not l.strip().startswith('#'): k, v = l.strip().split('=', 1); E[k.removeprefix('export ').strip()] = v.strip().strip('"\'')
G = os.environ.get('GRAFANA_URL', E.get('GRAFANA_URL', 'https://internal-grafana.cabi.org')).rstrip('/'); TOK = os.environ.get('GRAFANA_TOKEN', E['GRAFANA_TOKEN'])
req = urllib.request.Request(f'{G}/api/dashboards/uid/cabi-failed-logins', headers={'Authorization': f'Bearer {TOK}'})
d = json.load(urllib.request.urlopen(req, context=ssl.create_default_context(), timeout=60))['dashboard']
bk = f"failed-logins-before-admins-{time.strftime('%Y%m%d-%H%M')}.json"; json.dump(d, open(bk, 'w'), indent=2)
P = d['panels']
if any('login_admin_' in json.dumps(p.get('targets', [])) for p in P): sys.exit('Global administrators section is already on the dashboard - nothing to do.')

def find(pred, what):
    r = [p for p in P if pred(p)]
    if len(r) != 1: sys.exit(f'Could not find the {what} panel exactly once ({len(r)}) - nothing changed. Backup: {bk}')
    return r[0]
head = find(lambda p: p['type'] == 'text' and 'Executive team - failed sign-ins' in (p.get('options') or {}).get('content', ''), 'Executive heading')
stats = sorted([p for p in P if p['type'] == 'stat' and 'login_exec_' in json.dumps(p.get('targets', []))], key=lambda p: p['gridPos']['x'])
tbl = find(lambda p: p.get('title') == 'Executive team - failed sign-ins (24h)', 'Executive table')
rec = find(lambda p: p.get('title') == 'Executive team - recent failed sign-ins', 'Executive recent table')
exec_bottom = max(p['gridPos']['y'] + p['gridPos']['h'] for p in [head, *stats, tbl, rec])

def conv(o):
    s = json.dumps(o)
    for a, b in [('login_exec_', 'login_admin_'), ('Executive team', 'Global administrators'), ('Execs affected', 'Admins affected'),
                 ('Exec accounts watched', 'Admin accounts watched'), ('Exec ', 'Admin '), ('executive team accounts', 'Global Administrator accounts'),
                 ('of the 11 executive accounts', 'of the Global Administrator accounts'), ('executive accounts', 'Global Administrator accounts'),
                 ('Executive ', 'Global admin '), ('executive ', 'Global Administrator '), ('(should be 11)', '(looked up from Entra ID each run)')]:
        s = s.replace(a, b)
    return json.loads(s)
nid = max(p['id'] for p in P) + 1
def new(p):
    global nid
    q = conv(copy.deepcopy(p)); q['id'] = nid; nid += 1; return q

y0 = exec_bottom; out = []
h = new(head); h['gridPos'] = {'x': 0, 'y': y0, 'w': 24, 'h': 2}
h['options']['content'] = ('### Global administrators - failed sign-ins\nEvery account that holds **Global Administrator** (active or PIM-eligible), '
                           'looked up from Entra ID on every collector run. **Any red here is emailed to the SOC team** - a failed MFA or a lockout on an '
                           'admin account is the most urgent sign-in problem there is.')
out.append(h)
ad = [s for s in stats if 'addc_' in json.dumps(s.get('targets', []))]          # AD panel: admin accounts are cloud accounts - left out
sx = [s for s in stats if s not in ad]
ws = [24 // len(sx) + (1 if i < 24 % len(sx) else 0) for i in range(len(sx))]          # e.g. 5 tiles -> 5,5,5,5,4
for i, s in enumerate(sx):
    q = new(s); q['gridPos'] = {'x': sum(ws[:i]), 'y': y0 + 2, 'w': ws[i], 'h': 4}
    if 'Admin accounts watched' in json.dumps(q):                                  # use the collector's own count
        for t in q['targets']: t['expr'] = 'max(login_admin_accounts{job="logins"}) or (max(login_section_ok{job="logins",section="admins"}) - 1)'
    out.append(q)
t = new(tbl); t['gridPos'] = {'x': 0, 'y': y0 + 6, 'w': 24, 'h': 8}; out.append(t)
r = new(rec); r['gridPos'] = {'x': 0, 'y': y0 + 14, 'w': 24, 'h': 9}; out.append(r)
add = 23
for p in P:
    if p['gridPos']['y'] >= y0: p['gridPos']['y'] += add
d['panels'] = P + out
d.pop('id', None)
json.dump(d, open('failed-logins-with-admins.json', 'w'), indent=2)
print(f'Added {len(out)} panels (heading, {len(sx)} tiles, 2 tables) at row {y0}; moved the panels below down by {add}.')
print(f'Backup of the live dashboard: {bk}\nNext:  ~/scripts/import-dashboard.sh failed-logins-with-admins.json "Archive"')

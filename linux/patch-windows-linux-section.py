#!/usr/bin/env python3
"""Windows Server Health dashboard (cabi-windows): adds a "Linux servers (RHEL / MarkLogic)" section, so the MarkLogic servers sit
beside the Windows estate: tiles (servers, not reporting, CPU, disk, MarkLogic stopped, reboots, updates, uptime) and a per-server table.
Data: node_exporter (job="linux") + cabi-linux-updates.sh, recording rules from cabi-linux-alerts. Full detail stays on /d/cabi-linux.
Placed just above the "Performance" section (or at the end). Backs up first. Safe to re-run (replaces its own panels, ids 1701-1730).
   python3 patch-windows-linux-section.py            show what it would add
   python3 patch-windows-linux-section.py --apply    back up and save"""
import base64, json, os, subprocess, sys, time, urllib.request, urllib.error
UID = 'cabi-windows'; LO, HI = 1701, 1730
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/')
DS = {'type': 'prometheus', 'uid': '${datasource}'}
J = 'job="linux"'
LX = '/d/cabi-linux'
n = [LO]
def nid(): n[0] += 1; return n[0] - 1
def T(expr, ref='A', table=False):
    t = {'refId': ref, 'datasource': DS, 'expr': expr, 'instant': True}
    if table: t['format'] = 'table'
    return t
def steps(*s): return [{'color': c, 'value': v} for v, c in s]
def stat(title, expr, x, y, desc, st, unit='none', nov='0', w=3):
    return {'id': nid(), 'type': 'stat', 'title': title, 'description': desc, 'datasource': DS, 'gridPos': {'x': x, 'y': y, 'w': w, 'h': 4},
            'targets': [T(expr)], 'fieldConfig': {'defaults': {'unit': unit, 'decimals': 0, 'noValue': nov, 'color': {'mode': 'thresholds'},
            'thresholds': {'mode': 'absolute', 'steps': st}, 'links': [{'title': 'Open Linux Servers dashboard', 'url': LX}]}, 'overrides': []},
            'options': {'colorMode': 'background', 'graphMode': 'none', 'textMode': 'value', 'justifyMode': 'center',
                        'reduceOptions': {'calcs': ['lastNotNull'], 'fields': '', 'values': False}}}
RED1 = steps((None, 'green'), (1, 'red')); AMB1 = steps((None, 'green'), (1, 'orange'))
def col(name, props): return {'matcher': {'id': 'byName', 'options': name}, 'properties': props}
CT = {'id': 'custom.cellOptions', 'value': {'type': 'color-text'}}
def thr(*s): return {'id': 'thresholds', 'value': {'mode': 'absolute', 'steps': steps(*s)}}

y = 0
P = [{'id': nid(), 'type': 'row', 'title': 'Linux servers (RHEL / MarkLogic)', 'collapsed': False, 'gridPos': {'x': 0, 'y': y, 'w': 24, 'h': 1}, 'panels': []}]; y += 1
P += [stat('Linux servers', f'count(up{{{J}}})', 0, y, 'Linux servers with node_exporter (the MarkLogic RHEL servers).', steps((None, 'blue')), nov='-'),
      stat('Not reporting', f'count(up{{{J}}} == 0) or vector(0)', 3, y, 'node_exporter not answering: server down, service stopped or firewall.', RED1),
      stat('CPU > 90%', 'count(cabi:linux_cpu_used:percent > 90) or vector(0)', 6, y, 'Servers using over 90% CPU (5-minute average).', AMB1),
      stat('Disk under 15%', 'count(min by (instance) (cabi:linux_disk_free:percent) < 15) or vector(0)', 9, y,
           'Servers with a filesystem under 15% free. MarkLogic needs free space under /var/opt/MarkLogic for merges.', RED1),
      stat('MarkLogic stopped', f'count(max by (instance) (node_systemd_unit_state{{{J},name="MarkLogic.service",state="active"}}) == 0) or vector(0)', 12, y,
           'MarkLogic.service not active on a server that has it.', RED1),
      stat('Reboots due', f'count(max by (instance) (cabi_linux_reboot_required{{{J}}}) == 1) or vector(0)', 15, y,
           'Updates installed (usually kernel or glibc) that only take effect after a reboot. MarkLogic: one host at a time.', AMB1),
      stat('Updates pending', f'sum(cabi_linux_updates_pending_packages{{{J}}}) or vector(0)', 18, y,
           'Packages with updates waiting across all Linux servers (dnf / yum, checked every 6 hours).', steps((None, 'green'), (1, 'orange'), (50, 'red'))),
      stat('Longest uptime', f'max(time() - node_boot_time_seconds{{{J}}}) / 86400', 21, y,
           'Days since the longest-running Linux server last rebooted.', steps((None, 'green'), (60, 'orange'), (120, 'red')), unit='d', nov='-')]
y += 4
M = lambda e: f'max by (instance) ({e})'
P.append({'id': nid(), 'type': 'table', 'title': 'Linux server health', 'datasource': DS, 'gridPos': {'x': 0, 'y': y, 'w': 24, 'h': 9},
  'description': 'One row per Linux server: reporting, CPU, memory, the fullest filesystem, pending updates, reboot needed, MarkLogic service and uptime. Click a server for the Linux Servers dashboard.',
  'targets': [T(f'max by (instance, env) (up{{{J}}})', 'A', True),
              T(M('cabi:linux_cpu_used:percent'), 'B', True),
              T(M('cabi:linux_memory_used:percent'), 'C', True),
              T('min by (instance) (cabi:linux_disk_free:percent)', 'D', True),
              T(M(f'cabi_linux_updates_pending_packages{{{J}}}'), 'E', True),
              T(M(f'cabi_linux_reboot_required{{{J}}}'), 'F', True),
              T(M(f'node_systemd_unit_state{{{J},name="MarkLogic.service",state="active"}}'), 'G', True),
              T(M(f'time() - node_boot_time_seconds{{{J}}}'), 'H', True)],
  'transformations': [{'id': 'merge', 'options': {}},
                      {'id': 'filterFieldsByName', 'options': {'include': {'names': ['instance', 'env', 'Value #A', 'Value #B', 'Value #C', 'Value #D', 'Value #E', 'Value #F', 'Value #G', 'Value #H']}}},
                      {'id': 'organize', 'options': {'indexByName': {'instance': 0, 'env': 1, 'Value #A': 2, 'Value #B': 3, 'Value #C': 4, 'Value #D': 5, 'Value #E': 6, 'Value #F': 7, 'Value #G': 8, 'Value #H': 9},
                        'renameByName': {'instance': 'Server', 'env': 'Environment', 'Value #A': 'Up', 'Value #B': 'CPU %', 'Value #C': 'Memory %', 'Value #D': 'Fullest disk: free %',
                                         'Value #E': 'Updates pending', 'Value #F': 'Reboot needed', 'Value #G': 'MarkLogic', 'Value #H': 'Uptime'}}},
                      {'id': 'sortBy', 'options': {'sort': [{'field': 'Server'}]}}],
  'fieldConfig': {'defaults': {'custom': {'align': 'auto', 'filterable': True}, 'noValue': '-'}, 'overrides': [
      col('Server', [{'id': 'links', 'value': [{'title': 'Open on the Linux Servers dashboard', 'url': LX + '?var-instance=${__value.raw}'}]}]),
      col('Up', [{'id': 'custom.cellOptions', 'value': {'type': 'color-background', 'mode': 'basic'}}, {'id': 'custom.width', 'value': 70},
                 {'id': 'mappings', 'value': [{'type': 'value', 'options': {'1': {'text': 'Up', 'color': 'green'}, '0': {'text': 'DOWN', 'color': 'red'}}}]}]),
      col('CPU %', [CT, {'id': 'unit', 'value': 'percent'}, thr((None, 'green'), (80, 'orange'), (90, 'red'))]),
      col('Memory %', [CT, {'id': 'unit', 'value': 'percent'}, thr((None, 'green'), (85, 'orange'), (95, 'red'))]),
      col('Fullest disk: free %', [CT, {'id': 'unit', 'value': 'percent'}, {'id': 'decimals', 'value': 1}, thr((None, 'red'), (5, 'orange'), (15, 'green'))]),
      col('Updates pending', [CT, {'id': 'decimals', 'value': 0}, thr((None, 'green'), (1, 'orange'), (50, 'red'))]),
      col('Reboot needed', [CT, {'id': 'mappings', 'value': [{'type': 'value', 'options': {'0': {'text': 'No', 'color': 'green'}, '1': {'text': 'Yes', 'color': 'orange'}}}]}]),
      col('MarkLogic', [CT, {'id': 'mappings', 'value': [{'type': 'value', 'options': {'1': {'text': 'Running', 'color': 'green'}, '0': {'text': 'STOPPED', 'color': 'red'}}}]}]),
      col('Uptime', [{'id': 'unit', 'value': 'dtdurations'}, {'id': 'decimals', 'value': 0}])]},
  'options': {'showHeader': True, 'cellHeight': 'sm', 'footer': {'show': False, 'reducer': ['sum'], 'fields': ''}}})
y += 9
H = y

if '--print' in sys.argv: print(json.dumps(P, indent=1)); sys.exit()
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
d = r['dashboard']
old = [p for p in d['panels'] if LO <= (p.get('id') or 0) <= HI]
keep = [p for p in d['panels'] if p not in old]
ds = next((p['datasource'] for p in keep if isinstance(p.get('datasource'), dict) and p['datasource'].get('type') == 'prometheus'), None)
if ds:
    for p in P:
        if 'datasource' in p: p['datasource'] = ds
        for t in p.get('targets', []): t['datasource'] = ds
if old:   # close the gap left by an earlier copy
    oy0 = min(p['gridPos']['y'] for p in old); oh = max(p['gridPos']['y'] + p['gridPos']['h'] for p in old) - oy0
    for p in keep:
        if p['gridPos']['y'] >= oy0: p['gridPos']['y'] -= oh
rows = sorted([p for p in keep if p.get('type') == 'row'], key=lambda p: p['gridPos']['y'])
perf = next((p for p in rows if 'performance' in (p.get('title') or '').lower()), None)
end = max([p['gridPos']['y'] + p['gridPos']['h'] for p in keep] + [0])
y0 = perf['gridPos']['y'] if perf else end
print(('Replacing' if old else 'Adding') + f' the Linux section ({len(P)} panels) ' + ('above "Performance"' if perf else 'at the end'))
if '--apply' not in sys.argv: print('Nothing saved - run again with --apply'); sys.exit()
bk = os.path.expanduser('~/grafana-guides/backup'); os.makedirs(bk, exist_ok=True)
json.dump(r, open(f"{bk}/{UID}-{time.strftime('%Y%m%d-%H%M')}.json", 'w'))
for p in keep:
    if p['gridPos']['y'] >= y0: p['gridPos']['y'] += H
for p in P: p['gridPos']['y'] += y0
d['panels'] = sorted(keep + P, key=lambda p: (p['gridPos']['y'], p['gridPos']['x']))
code, res = api('/api/dashboards/db', {'dashboard': d, 'folderUid': r['meta'].get('folderUid', ''), 'overwrite': False, 'message': 'Linux servers (RHEL / MarkLogic) section'})
print(f'{UID}: {code} {res.get("status", res.get("message"))}')

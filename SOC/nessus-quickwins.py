#!/usr/bin/env python3
"""Nessus quick wins: pull the latest run of one scan (default: the one with "vlan 5" / "vlan5" in its name) and list the
critical / high findings grouped by FIX, so one action can clear many hosts. Read-only: it exports the scan, changes nothing in
Nessus. Uses the Nessus collector's API keys (found via its CronJob's secret) in memory - never printed or saved.
Run on kubernetes-master-01 as its:
  python3 nessus-quickwins.py                       list scans, pick the VLAN 5 one, report
  python3 nessus-quickwins.py --scan "Exact name"   a different scan
  python3 nessus-quickwins.py --severity medium     include mediums too
  python3 nessus-quickwins.py --exclude 'ubuntu|red hat|rhel|sql|[.]net'   leave out findings whose name / family match
Writes ~/nessus-quickwins-<scan>-<date>.csv (one row per fix, with hosts) and ~/nessus-quickwins-<scan>-<date>-hosts.csv."""
import base64, csv, json, os, re, ssl, subprocess, sys, time, urllib.request, xml.etree.ElementTree as ET
from collections import defaultdict
args = sys.argv[1:]
def opt(n, d=None): return args[args.index(n) + 1] if n in args and args.index(n) + 1 < len(args) else d
SCAN = opt('--scan'); EXCL = re.compile(opt('--exclude'), re.I) if opt('--exclude') else None; MINSEV = {'critical': 4, 'high': 3, 'medium': 2}[opt('--severity', 'high')]
def kj(*a):
    r = subprocess.run(['kubectl', '-n', 'monitoring', *a, '-o', 'json'], capture_output=True, text=True)
    if r.returncode: sys.exit(f"kubectl {' '.join(a)} failed: {r.stderr.strip()}")
    return json.loads(r.stdout)
# find the API keys the same way the Nessus collector gets them: its CronJob's secret (file mount or env), read in memory only
E, where = {}, []
for cj in kj('get', 'cronjobs')['items']:
    if 'nessus' not in cj['metadata']['name'].lower(): continue
    spec = cj['spec']['jobTemplate']['spec']['template']['spec']
    for v in spec.get('volumes', []):
        sec = (v.get('secret') or {}).get('secretName')
        if not sec: continue
        data = kj('get', 'secret', sec).get('data', {})
        keys = [i['key'] for i in (v['secret'].get('items') or [])] or list(data)
        for k in keys:
            if k not in data: continue
            txt = base64.b64decode(data[k]).decode(errors='replace')
            if 'NESSUS' not in txt: continue
            where.append(f'{sec}/{k}')
            for l in txt.splitlines():
                if '=' in l and not l.strip().startswith('#'): a, b = l.split('=', 1); E[a.removeprefix('export ').strip()] = b.strip().strip('"\'')
    for c in spec.get('containers', []):
        for ef in c.get('envFrom', []):
            sec = (ef.get('secretRef') or {}).get('name')
            if sec:
                for a, b in kj('get', 'secret', sec).get('data', {}).items():
                    if a.startswith('NESSUS'): E[a] = base64.b64decode(b).decode().strip(); where.append(f'{sec} (env)')
        for ev in c.get('env', []):
            ref = (ev.get('valueFrom') or {}).get('secretKeyRef')
            if ref and ev['name'].startswith('NESSUS'):
                E[ev['name']] = base64.b64decode(kj('get', 'secret', ref['name'])['data'][ref['key']]).decode().strip(); where.append(f"{ref['name']}/{ref['key']}")
            elif ev['name'].startswith('NESSUS') and ev.get('value'): E[ev['name']] = ev['value']
missing = [k for k in ('NESSUS_URL', 'NESSUS_ACCESS_KEY', 'NESSUS_SECRET_KEY') if not E.get(k)]
if missing: sys.exit('Could not find ' + ', '.join(missing) + ' via the Nessus collector CronJob (looked in: ' + (', '.join(where) or 'no secret found') + '). Nothing was printed or saved.')
print('Using the Nessus collector credentials from:', ', '.join(sorted(set(where))), '(not shown)')
C = ssl.create_default_context(); C.check_hostname = False; C.verify_mode = ssl.CERT_NONE        # self-signed Nessus certificate (as the collector)
def nessus(path, method='GET', body=None, raw=False):
    req = urllib.request.Request(E['NESSUS_URL'].rstrip('/') + path, method=method, data=json.dumps(body).encode() if body is not None else None,
        headers={'X-ApiKeys': f"accessKey={E['NESSUS_ACCESS_KEY']}; secretKey={E['NESSUS_SECRET_KEY']}", 'Content-Type': 'application/json'})
    with urllib.request.urlopen(req, timeout=180, context=C) as r: d = r.read()
    return d if raw else json.loads(d or b'{}')
scans = nessus('/scans').get('scans') or []
print('Scans visible:'); [print(f"  {s['name']}  ({s.get('status')}, last run {time.strftime('%d %b %Y %H:%M', time.localtime(s.get('last_modification_date') or 0))})") for s in scans]
pick = [s for s in scans if (s['name'] == SCAN if SCAN else re.search(r'vlan\s*-?\s*0?5\b', s['name'], re.I))]
if len(pick) != 1: sys.exit(f"\n{len(pick)} scans match - run again with --scan \"<exact name from the list above>\"")
s = pick[0]; print(f"\nUsing: {s['name']}  - exporting (can take a few minutes)...")
f = nessus(f"/scans/{s['id']}/export", 'POST', {'format': 'nessus'})['file']
for _ in range(120):
    if nessus(f"/scans/{s['id']}/export/{f}/status").get('status') == 'ready': break
    time.sleep(5)
else: sys.exit('Export not ready after 10 minutes')
root = ET.fromstring(nessus(f"/scans/{s['id']}/export/{f}/download", raw=True))
try:
    KEV = {v['cveID'] for v in json.load(urllib.request.urlopen('https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json', timeout=60))['vulnerabilities']}
except Exception: KEV = set(); print('(CISA KEV list not downloaded - using Nessus flags only)')
def kind(name, fam, sol):
    t = f'{name} {fam} {sol}'
    if re.search(r'unsupported|SEoL|end of life|no longer supported', t, re.I): return 'Replace / upgrade (end of life)'
    if re.search(r'^KB\d+|Windows Security Update|Microsoft Bulletins|Cumulative Update|Security Update for Microsoft (Windows|Office|\.NET|Exchange|SQL)', t, re.I): return 'Microsoft update (Heimdal / Windows Update)'
    if re.search(r'Ubuntu|Debian|Red Hat|RHEL|CentOS|Oracle Linux|Rocky|Alma|SUSE|Amazon Linux|Local Security Checks', fam, re.I): return 'Linux package update (apt / dnf)'
    if re.search(r'registry|EnableCertPaddingCheck|signing|cipher|SSL|TLS|protocol|Speculative|Spectre|Meltdown|configur|disable|Mitigation', t, re.I): return 'Configuration change'
    return 'Upgrade the application'
fix = defaultdict(lambda: {'hosts': set(), 'cves': set()}); host_rows = []; cred = {}
for rh in root.iter('ReportHost'):
    props = {t.get('name'): (t.text or '') for t in rh.iter('tag')}
    host = (props.get('host-fqdn') or props.get('netbios-name') or props.get('hostname') or rh.get('name') or '').lower()
    if not re.match(r'^\d+(\.\d+){3}$', host): host = host.split('.')[0]          # short names; IP-only hosts keep the full IP
    cred[host] = (props.get('Credentialed_Scan', '').lower() == 'true', props.get('operating-system', '').split('\n')[0][:40])
    for it in rh.iter('ReportItem'):
        sev = int(it.get('severity', '0'))
        if sev < MINSEV: continue
        g = lambda t: (it.findtext(t) or '').strip()
        cves = {c.text.strip() for c in it.findall('cve') if c.text}
        name, fam, sol = it.get('pluginName', ''), it.get('pluginFamily', ''), g('solution')
        if EXCL and EXCL.search(f'{name} {fam}'): continue
        k = fix[it.get('pluginID')]
        k.update(plugin=name, family=fam, solution=re.sub(r'\s+', ' ', sol)[:300], kind=kind(name, fam, sol), sev=max(k.get('sev', 0), sev),
                 exploit=k.get('exploit') or g('exploit_available').lower() == 'true', malware=k.get('malware') or g('exploited_by_malware').lower() == 'true',
                 kev=k.get('kev') or bool(cves & KEV) or bool(g('cisa-known-exploited')), patch_date=g('patch_publication_date')[:10], vpr=g('vpr_score'))
        k['hosts'].add(host); k['cves'] |= cves
        host_rows.append([host, props.get('host-ip', ''), {4: 'critical', 3: 'high', 2: 'medium'}[sev], name, k['kind']])
quick = lambda k: 0 if k['kind'].startswith('Replace') else 1
rows = sorted(fix.values(), key=lambda k: (-quick(k), -(k['kev'] or k['malware']), -len(k['hosts']), -k['sev']))
tag = re.sub(r'\W+', '-', s['name']).strip('-').lower(); day = time.strftime('%Y%m%d')
out = os.path.expanduser(f'~/nessus-quickwins-{tag}-{day}.csv')
with open(out, 'w', newline='') as fh:
    w = csv.writer(fh); w.writerow(['Fix type', 'Finding (Nessus plugin)', 'Worst severity', 'Hosts', 'Known exploited (KEV)', 'Exploit / malware', 'Patch date', 'CVEs', 'Solution', 'Host names'])
    for k in rows: w.writerow([k['kind'], k['plugin'], {4: 'critical', 3: 'high', 2: 'medium'}[k['sev']], len(k['hosts']), 'yes' if k['kev'] else '', 'malware' if k['malware'] else ('yes' if k['exploit'] else ''),
                               k['patch_date'], ' '.join(sorted(k['cves'])[:10]), k['solution'], ' '.join(sorted(k['hosts']))])
with open(out.replace('.csv', '-hosts.csv'), 'w', newline='') as fh:
    w = csv.writer(fh); w.writerow(['Host', 'IP', 'Severity', 'Finding', 'Fix type']); w.writerows(sorted(host_rows))
allhosts = {r[0] for r in host_rows}
noc = sorted(h for h, (c, o) in cred.items() if not c)
print(f"\nHosts scanned: {len(cred)} - logged in (credentialed): {len(cred) - len(noc)}, NOT logged in: {len(noc)}")
if noc: print('  Not logged in (patch checks missing - fix the scan credentials / firewall for these):\n    ' + '\n    '.join(f'{h}  {cred[h][1]}' for h in noc[:40]) + (f'\n    +{len(noc) - 40} more' if len(noc) > 40 else ''))
print(f"\n{len(rows)} different critical/high findings on {len(allhosts)} hosts.\n\nBy fix type:")
bt = defaultdict(lambda: [0, set()])
for k in rows: bt[k['kind']][0] += 1; bt[k['kind']][1] |= k['hosts']
for t, (n, h) in sorted(bt.items(), key=lambda x: -len(x[1][1])): print(f'  {t:45} {n:4} findings  {len(h):4} hosts')
print('\nTop 30 quick wins (one fix -> many hosts; known-exploited first):')
print(f"  {'Hosts':>5}  {'Sev':8} {'KEV':3} {'Fix type':42} Finding")
for k in [k for k in rows if quick(k)][:30]:
    print(f"  {len(k['hosts']):>5}  {('critical' if k['sev'] == 4 else 'high'):8} {'yes' if k['kev'] else '':3} {k['kind'][:42]:42} {k['plugin'][:90]}")
print(f'\nFull list: {out}\nPer host:  {out.replace(".csv", "-hosts.csv")}')

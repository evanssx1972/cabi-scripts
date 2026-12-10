#!/usr/bin/env python3
"""Heimdal patching success -> Pushgateway (job="heimdal") for the Heimdal Patching dashboard (uid cabi-heimdal).

Reads Heimdal Dashboard API 2.0 (Bearer API key + customerId, called from a trusted IP):
  /activeclients        every endpoint with the Heimdal agent (hostname, machine type, group policy, last seen)
  /microsoftUpdates     Microsoft updates per endpoint, one call per status (installed / notinstalled / failed)
                        over the last HEIMDAL_DAYS (default 90) days
and works out: patch compliance per endpoint (no critical/important update missing > 14 days = Cyber Essentials),
install success rate, failed installs, time from release to install, monthly trend, most-missing KBs.

  python3 heimdal-metrics.py              collect and push
  python3 heimdal-metrics.py --discover   print counts + the field names Heimdal returns (no push) - run this first
  python3 heimdal-metrics.py --dry-run    collect and print the metrics instead of pushing
Env: CRED_DIR (default ~/.config/cabi) holding heimdal.env; PUSHGATEWAY_URL (default http://pushgateway.monitoring.svc:9091)
heimdal.env: HEIMDAL_API_KEY, HEIMDAL_CUSTOMER_ID, optional HEIMDAL_URL, HEIMDAL_DAYS, HEIMDAL_CE_DAYS (14), HEIMDAL_ACTIVE_DAYS (14)
Stdlib only - no pip install needed."""
import json, os, re, sys, time, statistics, urllib.request, urllib.error
from collections import Counter, defaultdict
from datetime import datetime, timezone

DISCOVER, DRY = '--discover' in sys.argv, '--dry-run' in sys.argv
NOW, DAY = time.time(), 86400
CRED = os.environ.get('CRED_DIR', os.path.expanduser('~/.config/cabi'))
PGW = os.environ.get('PUSHGATEWAY_URL', 'http://pushgateway.monitoring.svc:9091').rstrip('/')


def log(*a): print(*a, file=sys.stderr, flush=True)


def envfile(name):
    out, p = {}, os.path.join(CRED, name)
    if os.path.exists(p):
        for line in open(p, encoding='utf-8'):
            line = line.strip()
            if line and not line.startswith('#') and '=' in line:
                k, v = line.split('=', 1)
                out[k.strip()] = v.strip().strip('"').strip("'")
    return out


E = envfile('heimdal.env')
for k in list(E): E[k] = os.environ.get(k, E[k])
BASE = E.get('HEIMDAL_URL', 'https://dashboard.heimdalsecurity.com/api/heimdalapi/2.0').rstrip('/')
DAYS = int(E.get('HEIMDAL_DAYS', 90))
CE_DAYS = int(E.get('HEIMDAL_CE_DAYS', 14))
ACTIVE_DAYS = int(E.get('HEIMDAL_ACTIVE_DAYS', 14))


def pick(d, *keys, default=''):
    """First non-empty value among keys (case-insensitive)."""
    low = {k.lower(): v for k, v in d.items()} if isinstance(d, dict) else {}
    for k in keys:
        v = low.get(k.lower())
        if v not in (None, '', [], {}): return v
    return default


def to_ts(v):
    if v in (None, ''): return 0
    if isinstance(v, (int, float)): return v / 1000 if v > 1e11 else float(v)
    s = str(v).strip().replace('Z', '+00:00')
    s = re.sub(r'\.(\d{6})\d+', r'.\1', s)
    for f in (None, '%Y-%m-%d %H:%M:%S', '%d/%m/%Y %H:%M:%S', '%Y-%m-%d', '%d/%m/%Y'):
        try:
            d = datetime.fromisoformat(s) if f is None else datetime.strptime(s[:19] if 'H' in f else s[:10], f)
            if d.tzinfo is None: d = d.replace(tzinfo=timezone.utc)
            return d.timestamp()
        except ValueError:
            continue
    return 0


def http(url):
    req = urllib.request.Request(url, headers={'Authorization': f"Bearer {E['HEIMDAL_API_KEY']}", 'Accept': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return r.status, json.loads(r.read() or b'null')
    except urllib.error.HTTPError as x:
        return x.code, x.read()[:300].decode('utf-8', 'replace')


def pages(path, extra=''):
    items, page = [], 1
    while page < 100:
        st, r = http(f"{BASE}/{path}?customerId={E['HEIMDAL_CUSTOMER_ID']}&pageNumber={page}&pageSize=1000{extra}")
        if st != 200:
            raise RuntimeError(f'{path} HTTP {st} {str(r)[:250]}' + (" - is this cluster's public IP trusted in Heimdal?" if st in (401, 403) else ''))
        data = r if isinstance(r, list) else next((r[k] for k in ('data', 'items', 'results', 'value', 'activeClients', 'updates')
                                                   if isinstance(r, dict) and isinstance(r.get(k), list)), [])
        items += data
        total = int(r.get('totalCount') or 0) if isinstance(r, dict) else 0
        if len(data) < 1000 or (total and len(items) >= total): break
        page += 1
        time.sleep(7)                                             # Heimdal: 10 requests / minute / endpoint
    return items


def norm_host(h): return str(h or '').split('.')[0].strip().lower()


def mtype(c):
    t = str(pick(c, 'machineType', 'deviceType', 'type')).lower()
    osn = str(pick(c, 'operatingSystem', 'os')).lower()
    if 'server' in t or 'server' in osn: return 'Server'
    if t in ('', 'none', 'unknown') and not osn: return 'Unknown'
    return 'Workstation'


def sev_class(u):
    """Heimdal often reports severity 'None' - fall back to category + CVSS (7+ = high/critical)."""
    s = str(pick(u, 'severity', 'msrcSeverity')).lower()
    cat = str(pick(u, 'categories', 'classification')).lower()
    try: cvss = float(pick(u, 'cvss', default=0) or 0)
    except (TypeError, ValueError): cvss = 0
    if s in ('critical', 'important') or ('security' in cat and cvss >= 7): return 'Critical/Important'
    if 'security' in cat or s in ('moderate', 'low') or cvss > 0: return 'Other security'
    return 'Non-security'


# ------------------------------------------------------------------ collect
if not E.get('HEIMDAL_API_KEY') or not E.get('HEIMDAL_CUSTOMER_ID'):
    sys.exit(f'heimdal.env not set up in {CRED} (HEIMDAL_API_KEY, HEIMDAL_CUSTOMER_ID)')
ok = {}
clients = []
try:
    clients = pages('activeclients'); ok['clients'] = 1
except RuntimeError as x:
    log('ERROR activeclients:', x); ok['clients'] = 0

start = datetime.fromtimestamp(NOW - DAYS * DAY, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
end = datetime.fromtimestamp(NOW, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
updates = {}
for status in ('installed', 'notinstalled', 'failed'):
    try:
        updates[status] = pages('microsoftUpdates', f'&windowsUpdateStatus={status}&startDate={start}&endDate={end}')
        ok[f'updates_{status}'] = 1
    except RuntimeError as x:
        log(f'WARN microsoftUpdates {status}:', x); updates[status] = []; ok[f'updates_{status}'] = 0
    time.sleep(7)

if DISCOVER:
    print(f'activeclients: {len(clients)}')
    if clients: print('  fields:', sorted(clients[0].keys())); print('  sample:', json.dumps(clients[0], default=str)[:600])
    for s, us in updates.items():
        print(f'microsoftUpdates {s}: {len(us)}')
        if us: print('  fields:', sorted(us[0].keys())); print('  sample:', json.dumps(us[0], default=str)[:600])
    print('machine types:', Counter(mtype(c) for c in clients))
    ids = {str(c.get(f)) for c in clients for f in ('id', 'clientInfoId', 'clientId') if c.get(f) not in (None, '')}
    ucid = {str(pick(u, 'clientInfoId', 'clientId')) for us in updates.values() for u in us}
    print(f'update clientInfoIds matching an endpoint id: {len(ucid & ids)} of {len(ucid)}')
    print('severity classes:', Counter(sev_class(u) for us in updates.values() for u in us))
    print('updates with a YYYY-MM release month in the name:', sum(1 for us in updates.values() for u in us if re.match(r'\s*20\d\d-\d\d', str(pick(u, 'updateName', 'title')))),
          'of', sum(len(us) for us in updates.values()))
    print('severity values:', Counter(str(pick(u, 'severity', 'msrcSeverity', 'classification')) for us in updates.values() for u in us))
    sys.exit(0)

# ------------------------------------------------------------------ endpoints
ep = {}                                                           # clientInfoId -> info
for c in clients:
    cid = str(pick(c, 'clientInfoId', 'id', 'clientId'))
    ep[cid] = {'host': norm_host(pick(c, 'hostname', 'hostName', 'computerName', 'name')) or cid,
               'type': mtype(c), 'policy': str(pick(c, 'currentGroupPolicy', 'groupPolicy', 'policyName', default='(none)')),
               'os': str(pick(c, 'operatingSystem', 'os')), 'ver': str(pick(c, 'version', 'agentVersion')),
               'seen': to_ts(pick(c, 'lastSeen', 'lastSeenDate', 'lastActivity', 'lastCheckIn')),
               'crit': 0, 'other': 0, 'oldest': 0, 'failed': 0, 'installed': 0}


# one endpoint per hostname: Heimdal keeps old records for re-imaged / re-installed machines - keep the most recent check-in
best = {}
for k, e in ep.items():
    b = best.get(e['host'])
    if b is None or e['seen'] > ep[b]['seen']: best[e['host']] = k
DUP = {k: best[e['host']] for k, e in ep.items() if best[e['host']] != k}
dup_records = len(DUP)
for k in DUP: ep.pop(k)
ALIAS = {}                                                        # other id fields on the client record -> endpoint key
for c in clients:
    key = str(pick(c, 'clientInfoId', 'id', 'clientId'))
    for f in ('id', 'clientInfoId', 'clientId'):
        if c.get(f) not in (None, ''): ALIAS[str(c[f])] = DUP.get(key, key)


def client_of(u):
    cid = str(pick(u, 'clientInfoId', 'clientId'))
    cid = ALIAS.get(cid, cid)
    if cid not in ep:                                             # update for an endpoint not in activeclients
        h = norm_host(pick(u, 'hostname', 'hostName', 'computerName'))
        cid = next((k for k, v in ep.items() if v['host'] == h), None) if h else None
    return cid


def kb_of(u):
    kb = str(pick(u, 'kb', 'kbId', 'kbArticle', 'kbNumber', 'articleId')).strip()
    if kb in ('-', '0', 'None'): kb = ''
    t = str(pick(u, 'updateName', 'title', 'name', 'updateTitle'))
    if not kb:
        m = re.search(r'KB\d{6,8}', t); kb = m.group(0) if m else ''
    if kb and not kb.upper().startswith('KB') and kb.isdigit(): kb = 'KB' + kb
    return kb or '(no KB)', t[:120]


def patch_tuesday(y, mth):
    d = datetime(y, mth, 1, 18, tzinfo=timezone.utc)                      # 18:00 UTC = 10:00 Pacific release
    return d.replace(day=1 + (1 - d.weekday()) % 7 + 7).timestamp()


def rel(u):
    """Release date: the API field if present, else the 'YYYY-MM' at the start of the update name (Patch Tuesday of that month)."""
    t = to_ts(pick(u, 'releaseDate', 'releasedDate', 'publishDate', 'datePublished'))
    if t: return t
    mm = re.match(r'\s*(20\d\d)-(0[1-9]|1[0-2])\b', str(pick(u, 'updateName', 'title', 'name')))
    return patch_tuesday(int(mm.group(1)), int(mm.group(2))) if mm else 0


inst = lambda u: to_ts(pick(u, 'installDate', 'installedDate', 'installationDate', 'timestamp', 'date', 'lastUpdated'))

status_sev = Counter()                                            # (status, sev) -> count
monthly = Counter()                                               # (month, status) -> count
ttp = defaultdict(list)                                           # sev -> days release -> install
ttp_type = defaultdict(list)
within = Counter(); within_tot = Counter()
missing_kb = defaultdict(lambda: {'n': 0, 'title': '', 'sev': '', 'oldest': 0})
failed_rows = []

seen_u = set(); unmatched = Counter()
for status, us in updates.items():
    for u in us:
        sev = sev_class(u); cid = client_of(u)
        key = (status, str(pick(u, 'clientInfoId', 'clientId')), str(pick(u, 'kb')), str(pick(u, 'updateName', 'title')))
        if key in seen_u: continue
        seen_u.add(key)
        if cid not in ep: unmatched[status] += 1
        status_sev[(status, sev)] += 1
        r = rel(u) or inst(u)
        if r: monthly[(datetime.fromtimestamp(r, timezone.utc).strftime('%Y-%m'), status)] += 1
        kb, title = kb_of(u)
        e = ep.get(cid)
        if status == 'installed':
            if e: e['installed'] += 1
            r0, i0 = rel(u), inst(u)
            if r0 and i0 and i0 >= r0:
                d = (i0 - r0) / DAY
                ttp[sev].append(d)
                if e: ttp_type[e['type']].append(d)
                within_tot[sev] += 1
                if d <= CE_DAYS: within[sev] += 1
        elif status == 'notinstalled':
            if e:
                if sev == 'Critical/Important':
                    e['crit'] += 1
                    r0 = rel(u) or inst(u)
                    if r0 and (not e['oldest'] or r0 < e['oldest']): e['oldest'] = r0
                else: e['other'] += 1
            m = missing_kb[kb]; m['n'] += 1; m['title'] = m['title'] or title; m['sev'] = sev
            r1 = rel(u) or inst(u)
            if r1 and (not m['oldest'] or r1 < m['oldest']): m['oldest'] = r1
        elif status == 'failed':
            if e: e['failed'] += 1
            failed_rows.append((e['host'] if e else str(pick(u, 'hostname', 'hostName', default=cid or '?')), e['type'] if e else 'Unknown',
                                kb, title, sev, inst(u) or r))

# endpoint state
for e in ep.values():
    age = (NOW - e['seen']) / DAY if e['seen'] else 9999
    e['active'] = age <= ACTIVE_DAYS
    over = e['crit'] and e['oldest'] and (NOW - e['oldest']) / DAY > CE_DAYS
    if not e['active']: e['state'] = 'Not checked in'
    elif over: e['state'] = f'Critical/Important missing > {CE_DAYS} days'
    elif e['crit']: e['state'] = f'Critical/Important due (< {CE_DAYS} days)'
    elif e['failed']: e['state'] = 'Install failures'
    elif e['other']: e['state'] = 'Only non-critical missing'
    else: e['state'] = 'Fully patched'
    e['compliant'] = 1 if e['active'] and not over else 0

# ------------------------------------------------------------------ metrics
FAM, HELP = {}, {}                                                # metric name -> sample lines (kept together for the Pushgateway)


def esc(v): return str(v).replace('\\', '\\\\').replace('"', '\\"').replace('\n', ' ')


def m(name, val, help_='', **lab):
    if help_ and name not in HELP: HELP[name] = help_
    ls = ','.join(f'{k}="{esc(v)}"' for k, v in lab.items())
    FAM.setdefault(name, []).append(f'{name}{{{ls}}} {val}' if ls else f'{name} {val}')

types = sorted({e['type'] for e in ep.values()}) or ['Server', 'Workstation']
for t in types:
    es = [e for e in ep.values() if e['type'] == t]; act = [e for e in es if e['active']]
    m('heimdal_endpoints', len(es), 'Endpoints with the Heimdal agent', type=t)
    m('heimdal_endpoints_active', len(act), f'Endpoints checked in within {ACTIVE_DAYS} days', type=t)
    m('heimdal_endpoints_compliant', sum(e['compliant'] for e in es), f'Active endpoints with no critical/important update missing > {CE_DAYS} days', type=t)
    m('heimdal_endpoints_fully_patched', sum(1 for e in act if e['state'] == 'Fully patched'), 'Active endpoints with nothing missing', type=t)
    m('heimdal_missing_updates', sum(e['crit'] for e in act), 'Missing updates on active endpoints', type=t, severity='Critical/Important')
    m('heimdal_missing_updates', sum(e['other'] for e in act), type=t, severity='Other')
for st, n in Counter((e['type'], e['state']) for e in ep.values()).items():
    m('heimdal_endpoints_by_state', n, 'Endpoints by worst patch state', type=st[0], state=st[1])
for st, n in Counter((e['type'], e['policy']) for e in ep.values() if e['active']).items():
    tot = n; comp = sum(e['compliant'] for e in ep.values() if e['active'] and e['type'] == st[0] and e['policy'] == st[1])
    m('heimdal_policy_endpoints', tot, 'Active endpoints per Heimdal group policy', type=st[0], policy=st[1])
    m('heimdal_policy_compliant', comp, 'Compliant endpoints per Heimdal group policy', type=st[0], policy=st[1])
for (s, sv), n in status_sev.items():
    m('heimdal_updates', n, f'Microsoft update records in the last {DAYS} days by status', status=s, severity=sv)
for (mo, s), n in sorted(monthly.items()):
    m('heimdal_updates_by_month', n, 'Update records by release month and status', month=mo, status=s)
for sv, ds in ttp.items():
    m('heimdal_days_to_patch', round(statistics.median(ds), 1), 'Days from release to install', severity=sv, stat='median')
    m('heimdal_days_to_patch', round(sorted(ds)[int(0.9 * (len(ds) - 1))], 1), severity=sv, stat='p90')
for t, ds in ttp_type.items():
    m('heimdal_days_to_patch_by_type', round(statistics.median(ds), 1), 'Median days from release to install', type=t)
for sv in within_tot:
    m('heimdal_installed_within_ce_ratio', round(within[sv] / within_tot[sv], 4), f'Share of installs done within {CE_DAYS} days of release', severity=sv)
inst_n = sum(n for (s, _), n in status_sev.items() if s == 'installed')
fail_n = sum(n for (s, _), n in status_sev.items() if s == 'failed')
m('heimdal_install_success_ratio', round(inst_n / (inst_n + fail_n), 4) if inst_n + fail_n else 'NaN', 'Installed / (installed + failed)')

for e in ep.values():
    lab = dict(host=e['host'], type=e['type'], policy=e['policy'], os=e['os'][:60], agent=e['ver'], state=e['state'])
    m('heimdal_endpoint_last_seen_timestamp', int(e['seen']), 'Endpoint last check-in (labels carry its patch state)', **lab)
    m('heimdal_endpoint_missing_critical', e['crit'], 'Critical/important updates missing', host=e['host'], type=e['type'])
    m('heimdal_endpoint_missing_other', e['other'], 'Other (non-critical) updates missing', host=e['host'], type=e['type'])
    m('heimdal_endpoint_failed', e['failed'], f'Failed installs in {DAYS} days', host=e['host'], type=e['type'])
    m('heimdal_endpoint_oldest_missing_days', round((NOW - e['oldest']) / DAY, 1) if e['oldest'] else 0,
      'Age of the oldest missing critical/important update', host=e['host'], type=e['type'])
    m('heimdal_endpoint_compliant', e['compliant'], f'1 = no critical/important update missing > {CE_DAYS} days', host=e['host'], type=e['type'])
for kb, v in sorted(missing_kb.items(), key=lambda x: -x[1]['n'])[:60]:
    m('heimdal_missing_kb_endpoints', v['n'], 'Endpoints missing this update', kb=kb, title=v['title'], severity=v['sev'],
      released=datetime.fromtimestamp(v['oldest'], timezone.utc).strftime('%Y-%m-%d') if v['oldest'] else '')
for host, t, kb, title, sv, ts in sorted(failed_rows, key=lambda x: -(x[5] or 0))[:300]:
    m('heimdal_failed_install_timestamp', int(ts or 0), 'Failed update installs (newest 300)', host=host, type=t, kb=kb, title=title, severity=sv)
for k, v in unmatched.items(): m('heimdal_updates_unmatched', v, 'Update records whose clientInfoId matched no endpoint', status=k)
for k, v in ok.items(): m('heimdal_section_ok', v, '1 = this API call worked on the last run', section=k)
m('heimdal_collector_last_run_timestamp', int(time.time()), 'Last run of the Heimdal collector')

m('heimdal_duplicate_endpoint_records', dup_records, 'Heimdal client records dropped because another record has the same hostname')
for n in FAM:                                                     # never send the same series twice (Pushgateway answers 400)
    seen_s, keep = set(), []
    for row_ in FAM[n]:
        sk = row_.rsplit(' ', 1)[0]
        if sk not in seen_s: seen_s.add(sk); keep.append(row_)
    FAM[n] = keep
L = [l for n, rows in FAM.items() for l in ([f'# HELP {n} {HELP[n]}'] if n in HELP else []) + [f'# TYPE {n} gauge'] + rows]
body = '\n'.join(L) + '\n'
if DRY:
    print(body); sys.exit(0)
req = urllib.request.Request(f'{PGW}/metrics/job/heimdal', data=body.encode(), method='PUT', headers={'Content-Type': 'text/plain'})
try:
    r = urllib.request.urlopen(req, timeout=60)
except urllib.error.HTTPError as x:
    sys.exit(f'Pushgateway refused the push: HTTP {x.code} {x.read()[:800].decode("utf-8", "replace")}')
with r:
    log(f'pushed {len(L)} lines: {len(ep)} endpoints, {inst_n} installed / {fail_n} failed / '
        f'{sum(n for (s, _), n in status_sev.items() if s == "notinstalled")} missing updates (HTTP {r.status})')
if not ok.get('clients'): sys.exit(1)

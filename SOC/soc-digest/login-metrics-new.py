#!/usr/bin/env python3
"""Failed logins -> Pushgateway (job="logins"). Read-only.
  Entra ID   : Microsoft Graph sign-in logs (app in mssecurity.env, needs AuditLog.Read.All). Skipped (login_section_ok=0) until granted.
  FortiGate  : FortiAnalyzer log search (faz.env) - firewall admin login failures, Wi-Fi 802.1X (RADIUS) failures, IPsec VPN negotiation failures.
  (Active Directory comes from the existing ad-dc collector; Grafana's own failed logins from its metrics.)
Files: /creds/mssecurity.env, /creds/faz.env (Secret login-collector-creds).   python3 login-metrics.py --debug  prints instead of pushing.
Runs every 15 minutes (CronJob monitoring/login-collector)."""
import json, os, ssl, sys, time, urllib.request, urllib.error, urllib.parse
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo
CRED = os.environ.get('CRED_DIR', '/creds'); DEBUG = '--debug' in sys.argv
PG = os.environ.get('PUSHGATEWAY_URL', 'http://pushgateway.monitoring.svc:9091')
def envfile(name):
    d = {}
    try:
        for l in open(os.path.join(CRED, name)):
            l = l.strip().replace('\r', '')
            if '=' in l and not l.startswith('#'):
                k, v = l.split('=', 1); d[k.strip().removeprefix('export ').strip()] = v.strip().strip('"').strip("'")
    except FileNotFoundError: pass
    return d
OUT, SEC = [], {}
def log(*a): print(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), *a, file=sys.stderr)
def esc(v): return str(v if v is not None else '').replace('\\', '\\\\').replace('"', '\\"').replace('\n', ' ').replace('\r', ' ')[:150]
def m(name, labels, value):
    try: value = float(value)
    except (TypeError, ValueError): return
    value = int(value) if value.is_integer() else round(value, 3)
    lab = ','.join(f'{k}="{esc(v)}"' for k, v in labels.items())
    OUT.append(f'login_{name}{{{lab}}} {value}' if lab else f'login_{name} {value}')
NOW = time.time()

# ------------------------------------------------------------------ Entra ID sign-ins
ENTRA_CAT = {50126: 'Wrong password', 50053: 'Locked out / malicious IP blocked', 50057: 'Account disabled', 50034: 'Unknown user',
             50055: 'Password expired', 50056: 'No password set', 53003: 'Blocked by Conditional Access', 530032: 'Blocked by security defaults',
             500121: 'MFA failed', 50158: 'External security challenge failed', 50173: 'Old token (password changed)', 50133: 'Old token (password changed)',
             50199: 'Interrupt (app consent prompt)', 81010: 'Seamless SSO failed', 81016: 'Seamless SSO failed', 700082: 'Token expired',
             50074: 'MFA required (interrupt)', 50076: 'MFA required (interrupt)', 50079: 'MFA registration required (interrupt)',
             50072: 'MFA registration required (interrupt)', 50140: 'Stay signed in prompt (interrupt)', 50097: 'Device authentication required (interrupt)',
             16000: 'Account selection (interrupt)', 16001: 'Account selection (interrupt)', 65001: 'Consent needed (interrupt)', 50125: 'Password reset prompt (interrupt)',
             50078: 'MFA expired (interrupt)', 50203: 'Authenticator not registered (interrupt)', 50089: 'Flow token expired (interrupt)',
             7000222: 'App client secret expired', 7000215: 'App used wrong client secret', 700016: 'App not found in tenant', 7000112: 'App disabled',
             50155: 'Device authentication failed', 16003: 'User not in tenant', 50014: 'Guest invitation not accepted', 50011: 'Reply URL mismatch (app config)'}
def _graph_get(url, tok, tries=5):
    """GET a Graph page; on HTTP 429/503/504 wait for Retry-After (max 60 s) and try again."""
    for i in range(tries):
        try:
            return json.load(urllib.request.urlopen(urllib.request.Request(url, headers={'Authorization': f'Bearer {tok}'}), timeout=120))
        except urllib.error.HTTPError as x:
            if x.code not in (429, 503, 504) or i == tries - 1: raise
            wait = min(int(x.headers.get('Retry-After') or 0) or 10 * (i + 1), 60)
            log(f'Graph HTTP {x.code} (throttled) - waiting {wait}s, retry {i + 1}/{tries - 1}'); time.sleep(wait)
# ------------------------------------------------------------------ Executive team (highlighted on Failed logins + SOC, emailed to the SOC team)
EXEC_TEAM = {'a.robinson@cabi.org': 'Andy Robinson', 'c.mcnamara@cabi.org': 'Caroline McNamara', 'd.elger@cabi.org': 'Daniel Elger',
             'd.croft@cabi.org': 'Debbie Croft', 'g.pitts@cabi.org': 'Gary Pitts', 'l.kimutai@cabi.org': 'Leonard Kimutai',
             'l.copsey@cabi.org': 'Linda Copsey', 'p.ombonyo@cabi.org': 'Phyllis Engefu Ombonyo', 's.brannan@cabi.org': 'Samantha Brannan',
             's.holmes@cabi.org': 'Sarah Holmes', 'u.kuhlmann@cabi.org': 'Ulrich Kuhlmann'}
EXEC_RISKY = ('MFA failed', 'Locked out / malicious IP blocked', 'Blocked by Conditional Access', 'Blocked by security defaults',
              'External security challenge failed')
def watch(prefix, people, rows, label):
    """Per-person failed sign-in metrics (login_<prefix>_*) for a watched group of accounts."""
    by = {}
    for r in rows:
        u = (r.get('userPrincipalName') or '').strip().lower()
        if u in people and not r['_int']: by.setdefault(u, []).append(r)
    for u, name in people.items():
        rs = by.get(u, []); lab = {'user': u, 'name': name}; new = [r for r in rs if r['_t'] > NOW - 900]
        m(f'{prefix}_failures_24h', lab, len(rs)); m(f'{prefix}_failures_15m', lab, len(new))
        m(f'{prefix}_risky_24h', lab, sum(1 for r in rs if r['_cat'] in EXEC_RISKY)); m(f'{prefix}_risky_15m', lab, sum(1 for r in new if r['_cat'] in EXEC_RISKY))
        m(f'{prefix}_ips_24h', lab, len({r.get('ipAddress') or '?' for r in rs})); m(f'{prefix}_countries_24h', lab, len({r['_cc'] for r in rs}))
        if not rs: continue
        m(f'{prefix}_last_failure_timestamp', lab, max(r['_t'] for r in rs))
        cats = {}
        for r in rs: cats[r['_cat']] = cats.get(r['_cat'], 0) + 1
        for c, n in cats.items(): m(f'{prefix}_failures_by_reason_24h', {**lab, 'category': c}, n)
        for r in sorted(rs, key=lambda r: -r['_t'])[:10]:
            m(f'{prefix}_recent_failure', {**lab, 'category': r['_cat'], 'app': r.get('appDisplayName') or '', 'ip': r.get('ipAddress') or '',
                                           'country': r['_cc'], 'reason': (r.get('status') or {}).get('failureReason') or ''}, r['_t'])
    log(f'{label}:', sum(len(v) for v in by.values()), 'failed sign-ins in 24h across', len(by), 'of', len(people), 'accounts')
def exec_team(rows): watch('exec', EXEC_TEAM, rows, 'exec team')
# ------------------------------------------------------------------ Global administrators (added 16 Dec 2026)
# Looked up from Entra ID every run, so the list follows role changes. Needs RoleManagement.Read.Directory.
# Active assignments + PIM-eligible (if readable); role-assignable groups are expanded to their users; service principals skipped.
# Finding nobody counts as a failure (login_section_ok{section="admins"}=0) - every tenant has at least one Global Administrator.
GA_TEMPLATE = '62e90394-69f5-4237-9190-012177145e10'
def global_admins(tok):
    """Users holding Global Administrator: active assignments (roleAssignments), plus PIM-eligible ones when the app may read them
    (RoleEligibilitySchedule.Read.Directory - skipped quietly if not). Assignments to a group are expanded to the group's users."""
    G = 'https://graph.microsoft.com/v1.0'
    people, kinds = {}, {}
    seen_ids = set()
    def add(o, via):
        upn = (o.get('userPrincipalName') or '').strip().lower()
        t = (o.get('@odata.type') or '').rsplit('.', 1)[-1] or ('user' if upn else 'unknown')
        oid = o.get('id') or ''
        if oid and (oid, via) in seen_ids: return            # the same person can hold several assignments
        seen_ids.add((oid, via)); kinds[f'{t} ({via})'] = kinds.get(f'{t} ({via})', 0) + 1
        if t == 'user' and not upn and oid:                   # $expand=principal sometimes returns only the id - look the user up
            try:
                u = _graph_get(f"{G}/users/{oid}?$select=id,displayName,userPrincipalName", tok)
                upn = (u.get('userPrincipalName') or '').strip().lower(); o = {**o, **u}
            except urllib.error.HTTPError as x: log('global admins: could not read user', oid, 'HTTP', x.code)
        if upn: people[upn] = o.get('displayName') or upn; return
        if t == 'group' and o.get('id'):
            url = f"{G}/groups/{o['id']}/transitiveMembers?$select=id,displayName,userPrincipalName"
            while url:
                r = _graph_get(url, tok)
                for x in r.get('value', []):
                    u = (x.get('userPrincipalName') or '').strip().lower()
                    if u: people[u] = x.get('displayName') or u
                url = r.get('@odata.nextLink')
    flt = urllib.parse.quote(f"roleDefinitionId eq '{GA_TEMPLATE}'")
    url = f'{G}/roleManagement/directory/roleAssignments?$filter={flt}&$expand=principal'
    while url:
        r = _graph_get(url, tok)
        for a in r.get('value', []): add(a.get('principal') or {}, 'active')
        url = r.get('@odata.nextLink')
    try:
        url = f'{G}/roleManagement/directory/roleEligibilitySchedules?$filter={flt}&$expand=principal'
        while url:
            r = _graph_get(url, tok)
            for a in r.get('value', []): add(a.get('principal') or {}, 'eligible')
            url = r.get('@odata.nextLink')
    except urllib.error.HTTPError as x: log('global admins: PIM-eligible list not readable (HTTP', x.code, ') - active assignments only')
    log('global admins found:', len(people), 'distinct users;', ', '.join(f'{k}: {v}' for k, v in sorted(kinds.items())) or 'no assignments returned')
    return people
def entra():
    e = envfile('mssecurity.env')
    if not e.get('MS_TENANT_ID'): SEC['entra'] = 0; return
    try:
        body = urllib.parse.urlencode({'grant_type': 'client_credentials', 'client_id': e['MS_CLIENT_ID'], 'client_secret': e['MS_CLIENT_SECRET'],
                                       'scope': 'https://graph.microsoft.com/.default'}).encode()
        tok = json.load(urllib.request.urlopen(f"https://login.microsoftonline.com/{e['MS_TENANT_ID']}/oauth2/v2.0/token", body, timeout=30))['access_token']
    except Exception as x: log('WARN entra token:', x); SEC['entra'] = 0; return
    since = (datetime.now(ZoneInfo('UTC')) - timedelta(hours=24)).strftime('%Y-%m-%dT%H:%M:%SZ')
    url = ('https://graph.microsoft.com/v1.0/auditLogs/signIns?$top=999&$filter=' +
           urllib.parse.quote(f'createdDateTime ge {since} and status/errorCode ne 0') +
           '&$select=createdDateTime,userPrincipalName,appDisplayName,ipAddress,location,status,clientAppUsed,conditionalAccessStatus')
    rows, pages = [], 0
    while url and pages < 15:
        try:
            r = _graph_get(url, tok)
        except urllib.error.HTTPError as x:
            log('WARN entra sign-ins HTTP', x.code, x.read()[:200]); SEC['entra'] = 0; return
        rows += r.get('value', []); url = r.get('@odata.nextLink'); pages += 1
    SEC['entra'] = 1
    def ts(s):
        try: return datetime.strptime(s[:19], '%Y-%m-%dT%H:%M:%S').replace(tzinfo=ZoneInfo('UTC')).timestamp()
        except Exception: return 0
    for r in rows:
        c = (r.get('status') or {}).get('errorCode') or 0
        r['_cat'] = ENTRA_CAT.get(c, f'Other ({c})'); r['_int'] = 'interrupt' in r['_cat']; r['_t'] = ts(r.get('createdDateTime', ''))
        r['_cc'] = ((r.get('location') or {}).get('countryOrRegion')) or '?'
    real = [r for r in rows if not r['_int']]
    def count(rs, key): d = {}; [d.__setitem__(key(r), d.get(key(r), 0) + 1) for r in rs]; return d
    for cat, n in count(rows, lambda r: r['_cat']).items():
        kind = 'interrupt' if 'interrupt' in cat else 'failure'
        m('failures_24h', {'source': 'Entra ID', 'category': cat, 'kind': kind}, n)
        m('failures_15m', {'source': 'Entra ID', 'category': cat, 'kind': kind}, sum(1 for r in rows if r['_cat'] == cat and r['_t'] > NOW - 900))
    for cc, n in count(real, lambda r: r['_cc']).items(): m('entra_failures_by_country_24h', {'country': cc}, n)
    for app, n in sorted(count(real, lambda r: r.get('appDisplayName') or '?').items(), key=lambda x: -x[1])[:15]: m('entra_failures_by_app_24h', {'app': app}, n)
    for u, n in sorted(count(real, lambda r: r.get('userPrincipalName') or '?').items(), key=lambda x: -x[1])[:25]:
        m('top_user_24h', {'source': 'Entra ID', 'user': u}, n)
    byip = {}
    for r in real: byip.setdefault((r.get('ipAddress') or '?', r['_cc']), []).append(r)
    for (ip, cc), rs in sorted(byip.items(), key=lambda x: -len(x[1]))[:25]:
        m('top_ip_24h', {'source': 'Entra ID', 'ip': ip, 'country': cc}, len(rs))
        m('ip_distinct_users_24h', {'source': 'Entra ID', 'ip': ip, 'country': cc}, len({r.get('userPrincipalName') for r in rs}))
    exec_team(rows)
    try:
        ga = global_admins(tok); SEC['admins'] = 1 if ga else 0; m('admin_accounts', {}, len(ga))
        watch('admin', ga, rows, 'global admins')
    except Exception as x: log('WARN global admins (needs RoleManagement.Read.Directory):', x); SEC['admins'] = 0
    for r in sorted(real, key=lambda r: -r['_t'])[:60]:
        m('recent_failure', {'source': 'Entra ID', 'category': r['_cat'], 'device': r.get('appDisplayName') or '', 'user': r.get('userPrincipalName') or '',
                             'ip': r.get('ipAddress') or '', 'country': r['_cc'], 'reason': (r.get('status') or {}).get('failureReason') or ''}, r['_t'])

# ------------------------------------------------------------------ FortiGate (FortiAnalyzer)
FAZ_CATS = [('Firewall admin login', 'logdesc=="Admin login failed"'),
            ('Wi-Fi 802.1X (RADIUS)', 'logdesc=="Wireless client RADIUS authentication failure"'),
            ('IPsec VPN - proposal mismatch', 'subtype=="vpn" and status=="negotiate_error"'),
            ('IPsec VPN - negotiation failed', 'subtype=="vpn" and status=="failure"')]
def faz():
    e = envfile('faz.env')
    if not e.get('FAZ_URL'): SEC['fortigate'] = 0; return
    ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    tz = ZoneInfo(e.get('FAZ_TZ', 'Europe/London')); adom = e.get('FAZ_LOGIN_ADOM', 'root')
    def rpc(body):
        req = urllib.request.Request(e['FAZ_URL'].rstrip('/') + '/jsonrpc', json.dumps(body).encode(),
                                     headers={'Authorization': f"Bearer {e['FAZ_API_KEY']}", 'Content-Type': 'application/json'})
        return json.load(urllib.request.urlopen(req, context=ctx, timeout=120))
    def search(flt, hours, rows=0):
        end = datetime.now(tz); start = end - timedelta(hours=hours); f = '%Y-%m-%d %H:%M:%S'
        r = rpc({'jsonrpc': '2.0', 'id': 1, 'method': 'add', 'params': [{'url': f'/logview/adom/{adom}/logsearch', 'apiver': 3, 'logtype': 'event',
               'device': [{'devid': 'All_FortiGate'}], 'time-order': 'desc', 'time-range': {'start': start.strftime(f), 'end': end.strftime(f)}, 'filter': flt}]})
        tid = (r.get('result') or {}).get('tid')
        if not tid: raise RuntimeError(f'search did not start: {str(r)[:150]}')
        for _ in range(45):
            g = rpc({'jsonrpc': '2.0', 'id': 2, 'method': 'get', 'params': [{'url': f'/logview/adom/{adom}/logsearch/{tid}', 'apiver': 3, 'offset': 0, 'limit': max(rows, 1)}]})
            if (g.get('result') or {}).get('percentage') == 100: break
            time.sleep(2)
        else: raise RuntimeError('search did not finish')
        return g['result'].get('total-count', 0), (g['result'].get('data') or [])[:rows] if rows else []
    def ets(r):
        for k in ('eventtime', 'itime_t'):
            v = r.get(k)
            try:
                v = float(v)
                return v / 1e9 if v > 1e17 else v / 1e6 if v > 1e14 else v / 1e3 if v > 1e11 else v
            except (TypeError, ValueError): pass
        try: return datetime.strptime(f"{r.get('date')} {r.get('time')}", '%Y-%m-%d %H:%M:%S').replace(tzinfo=tz).timestamp()
        except Exception: return NOW
    ok = 1
    for cat, flt in FAZ_CATS:
        try:
            n24, rows = search(flt, 24, 100); n15, _ = search(flt, 0.25)
        except Exception as x: log('WARN fortigate', cat, x); ok = 0; continue
        m('failures_24h', {'source': 'FortiGate', 'category': cat, 'kind': 'failure'}, n24)
        m('failures_15m', {'source': 'FortiGate', 'category': cat, 'kind': 'failure'}, n15)
        ips = {}
        for r in rows:
            ip = r.get('remip') or r.get('srcip') or ''; cc = urllib.parse.unquote(r.get('srccountry') or '')
            ips.setdefault((ip, cc), set()).add(r.get('user') or r.get('xauthuser') or r.get('stamac') or '')
        for (ip, cc), us in sorted(ips.items(), key=lambda x: -len(x[1]))[:15]:
            m('top_ip_recent', {'source': 'FortiGate', 'category': cat, 'ip': ip, 'country': cc}, sum(1 for r in rows if (r.get('remip') or r.get('srcip') or '') == ip))
        seen = set()
        for r in rows:
            user = r.get('user') or r.get('xauthuser') or r.get('dstuser') or r.get('stamac') or ''
            ip = r.get('remip') or r.get('srcip') or ''; key = (r.get('devname'), user, ip, r.get('reason'))
            if key in seen: continue
            seen.add(key)
            if len(seen) > 30: break
            m('recent_failure', {'source': 'FortiGate', 'category': cat, 'device': r.get('devname') or '', 'user': user, 'ip': ip,
                                 'country': urllib.parse.unquote(r.get('srccountry') or ''), 'reason': r.get('reason') or r.get('msg') or ''}, ets(r))
    SEC['fortigate'] = ok

for name, fn in (('entra', entra), ('fortigate', faz)):
    try: fn()
    except Exception as x: log('WARN section', name, x); SEC[name] = 0
for s, v in SEC.items(): m('section_ok', {'section': s}, v)
up = 1 if any(SEC.values()) else 0
m('up', {}, up); m('collector_last_run_timestamp', {}, int(time.time()))
seen, body = set(), []
for l in OUT:
    k = l.rsplit(' ', 1)[0]
    if k not in seen: seen.add(k); body.append(l)
data = ('\n'.join(body) + '\n').encode()
if DEBUG: print(data.decode()); log(len(body), 'series; sections', SEC); sys.exit(0)
try:
    urllib.request.urlopen(urllib.request.Request(f'{PG}/metrics/job/logins', data=data, method='PUT' if up else 'POST'), timeout=30)
    log('pushed', len(body), 'series; sections', SEC)
except Exception as x: log('ERROR push failed:', x); sys.exit(1)


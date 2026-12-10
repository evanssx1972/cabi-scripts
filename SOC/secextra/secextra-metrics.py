#!/usr/bin/env python3
"""Security extras -> Pushgateway (job="secextra") for the SOC dashboard. Read-only.
  1. Entra ID privileged role changes (directory audit log, 7 days) + who holds the privileged roles now
  2. MFA coverage (authentication methods registration report)
  3. Entra app registration secret / certificate expiry
  4. FortiGate configuration changes (FortiAnalyzer event log, 7 days)
Credentials (Secret secextra-collector-creds): /creds/mssecurity.env (MS_TENANT_ID, MS_CLIENT_ID, MS_CLIENT_SECRET) and /creds/faz.env
(FAZ_URL, FAZ_API_KEY, FAZ_LOGIN_ADOM, FAZ_TZ) - the same files the login collector uses.
Graph application permissions needed (admin consent):  AuditLog.Read.All, RoleManagement.Read.Directory, Application.Read.All,
UserAuthenticationMethod.Read.All.  A section without its permission is skipped and reported as secextra_section_ok{section}=0.
   python3 secextra-metrics.py --debug     print instead of pushing (and the HTTP status of each Graph call)
Runs hourly (CronJob monitoring/secextra-collector)."""
import json, os, ssl, sys, time, urllib.request, urllib.error, urllib.parse
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo
CRED = os.environ.get('CRED_DIR', '/creds'); DEBUG = '--debug' in sys.argv
PG = os.environ.get('PUSHGATEWAY_URL', 'http://pushgateway.monitoring.svc:9091')
NOW = time.time(); OUT, SEC = [], {}
PRIV = {'Global Administrator', 'Privileged Role Administrator', 'Security Administrator', 'User Administrator', 'Exchange Administrator',
        'SharePoint Administrator', 'Application Administrator', 'Cloud Application Administrator', 'Intune Administrator',
        'Conditional Access Administrator', 'Authentication Administrator', 'Privileged Authentication Administrator',
        'Helpdesk Administrator', 'Billing Administrator', 'Hybrid Identity Administrator', 'Azure AD Joined Device Local Administrator',
        'Groups Administrator', 'Teams Administrator', 'Compliance Administrator'}

def envfile(name):
    d = {}
    try:
        for l in open(os.path.join(CRED, name)):
            l = l.strip().replace('\r', '')
            if '=' in l and not l.startswith('#'):
                k, v = l.split('=', 1); d[k.strip().removeprefix('export ').strip()] = v.strip().strip('"').strip("'")
    except FileNotFoundError: pass
    return d
def log(*a): print(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), *a, file=sys.stderr)
def esc(v): return str(v if v is not None else '').replace('\\', '\\\\').replace('"', '\\"').replace('\n', ' ').replace('\r', ' ')[:150]
def m(name, labels, value):
    try: value = float(value)
    except (TypeError, ValueError): return
    value = int(value) if value.is_integer() else round(value, 3)
    lab = ','.join(f'{k}="{esc(v)}"' for k, v in labels.items())
    OUT.append(f'secextra_{name}{{{lab}}} {value}' if lab else f'secextra_{name} {value}')
def iso(s):
    """Graph time (2026-12-03T10:15:02.1234567Z) -> epoch seconds (UTC)"""
    try: return datetime.strptime(str(s)[:19], '%Y-%m-%dT%H:%M:%S').replace(tzinfo=timezone.utc).timestamp() if s else None
    except ValueError: return None

# ------------------------------------------------------------------ Microsoft Graph
E = envfile('mssecurity.env'); TOK = None
def graph_token():
    body = urllib.parse.urlencode({'grant_type': 'client_credentials', 'client_id': E['MS_CLIENT_ID'], 'client_secret': E['MS_CLIENT_SECRET'],
                                   'scope': 'https://graph.microsoft.com/.default'}).encode()
    return json.load(urllib.request.urlopen(f"https://login.microsoftonline.com/{E['MS_TENANT_ID']}/oauth2/v2.0/token", body, timeout=30))['access_token']
def graph(url, maxpages=30):
    """All pages of a Graph list. Raises PermissionError on 401/403 (missing permission / licence)."""
    if not url.startswith('http'): url = 'https://graph.microsoft.com/v1.0' + url
    rows, n = [], 0
    while url and n < maxpages:
        req = urllib.request.Request(url, headers={'Authorization': f'Bearer {TOK}', 'ConsistencyLevel': 'eventual'})
        for i in range(5):
            try: r = json.load(urllib.request.urlopen(req, timeout=120)); break
            except urllib.error.HTTPError as x:
                if x.code in (429, 503, 504) and i < 4:     # throttled: wait as told (max 60 s) and retry
                    wait = min(int(x.headers.get('Retry-After') or 0) or 10 * (i + 1), 60)
                    log(f'Graph HTTP {x.code} - waiting {wait}s, retry {i + 1}/4'); time.sleep(wait); continue
                msg = x.read()[:300].decode('utf-8', 'replace')
                if x.code in (401, 403): raise PermissionError(f'HTTP {x.code} {msg}')
                raise RuntimeError(f'HTTP {x.code} {msg}')
        rows += r.get('value', []); url = r.get('@odata.nextLink'); n += 1
    if DEBUG: log('graph', url and 'more pages' or 'ok', len(rows), 'rows')
    return rows

def roles():
    # who holds the privileged roles now
    held = graph('/directoryRoles?$expand=members($select=id,displayName,userPrincipalName)')
    for r in held:
        name = r.get('displayName', '')
        mem = [x for x in r.get('members') or []]
        m('role_members', {'role': name, 'privileged': 'yes' if name in PRIV else 'no'}, len(mem))
        if name in PRIV:
            for x in mem[:40]:
                m('role_member', {'role': name, 'member': x.get('userPrincipalName') or x.get('displayName') or x.get('id', ''),
                                  'kind': 'user' if x.get('userPrincipalName') else 'service principal / group'}, 1)
    # role changes in the directory audit log (7 days)
    since = (datetime.now(timezone.utc) - timedelta(days=7)).strftime('%Y-%m-%dT%H:%M:%SZ')
    rows = graph('/auditLogs/directoryAudits?$top=999&$filter=' + urllib.parse.quote(f"category eq 'RoleManagement' and activityDateTime ge {since}"))
    n24 = n7 = p24 = p7 = 0; kept = 0
    for a in sorted(rows, key=lambda a: a.get('activityDateTime', ''), reverse=True):
        t = iso(a.get('activityDateTime')) or NOW
        role, target = '', ''
        for tr in a.get('targetResources') or []:
            if tr.get('type') in ('User', 'ServicePrincipal', 'Group') and not target:
                target = tr.get('userPrincipalName') or tr.get('displayName') or ''
            for mp in tr.get('modifiedProperties') or []:
                if mp.get('displayName') in ('Role.DisplayName', 'RoleDefinition.DisplayName') and not role:
                    role = (mp.get('newValue') or mp.get('oldValue') or '').strip('"')
            if tr.get('type') == 'Role' and not role: role = tr.get('displayName') or ''
        ib = a.get('initiatedBy') or {}
        who = ((ib.get('user') or {}).get('userPrincipalName')) or ((ib.get('app') or {}).get('displayName')) or '?'
        act = a.get('activityDisplayName', '')
        n7 += 1; n24 += t > NOW - 86400
        if role in PRIV: p7 += 1; p24 += t > NOW - 86400
        if kept < 40:
            m('role_change', {'activity': act, 'role': role, 'target': target, 'by': who, 'result': a.get('result', ''),
                              'privileged': 'yes' if role in PRIV else 'no'}, t); kept += 1
    m('role_changes', {'period': '24h'}, n24); m('role_changes', {'period': '7d'}, n7)
    m('privileged_role_changes', {'period': '24h'}, p24); m('privileged_role_changes', {'period': '7d'}, p7)

def mfa():
    rows = graph('/reports/authenticationMethods/userRegistrationDetails?$top=999', maxpages=60)
    mem = [r for r in rows if (r.get('userType') or 'member').lower() == 'member']
    m('users', {'type': 'member'}, len(mem))
    m('users_mfa_registered', {}, sum(1 for r in mem if r.get('isMfaRegistered')))
    m('users_mfa_capable', {}, sum(1 for r in mem if r.get('isMfaCapable')))
    m('users_passwordless_capable', {}, sum(1 for r in mem if r.get('isPasswordlessCapable')))
    adm = [r for r in mem if r.get('isAdmin')]
    m('admins', {}, len(adm)); m('admins_without_mfa', {}, sum(1 for r in adm if not r.get('isMfaRegistered')))
    for r in [r for r in adm if not r.get('isMfaRegistered')][:30]:
        m('admin_without_mfa', {'user': r.get('userPrincipalName', '')}, 1)
    meth = {}
    for r in mem:
        for x in r.get('methodsRegistered') or []: meth[x] = meth.get(x, 0) + 1
    for k, v in meth.items(): m('users_by_method', {'method': k}, v)

def apps():
    """Per app: the LATEST-expiring credential decides whether the app keeps working (older ones are normally superseded).
    So: apps whose newest secret/certificate expires within 30 days = need renewing; apps where every credential has expired = broken if
    still used; expired credentials still attached = clean-up (credential sprawl)."""
    rows = graph('/applications?$select=displayName,appId,passwordCredentials,keyCredentials&$top=999')
    renew30 = dead = stale = total = 0; sprawl = []
    for a in rows:
        ends = [(iso(c.get('endDateTime')), kind) for kind, cs in (('secret', a.get('passwordCredentials') or []), ('certificate', a.get('keyCredentials') or []))
                for c in cs if iso(c.get('endDateTime'))]
        if not ends: continue
        total += len(ends)
        latest, kind = max(ends)
        exp = sum(1 for e, _ in ends if e < NOW); stale += exp
        name, aid = a.get('displayName', ''), a.get('appId', '')
        if latest < NOW: dead += 1
        elif latest < NOW + 30 * 86400: renew30 += 1
        if latest < NOW + 90 * 86400 and latest > NOW - 180 * 86400:
            m('app_latest_credential_expiry_timestamp', {'app': name, 'app_id': aid, 'type': kind, 'credentials': len(ends)}, latest)
        if exp: sprawl.append((exp, len(ends), name, aid))
    # grouped by display name (many tenants have dozens of apps with the same name, e.g. "Workflow")
    byname = {}
    for exp, n, name, aid in sprawl:
        g = byname.setdefault(name, [0, 0, 0]); g[0] += exp; g[1] += n; g[2] += 1
    for name, (exp, n, napps) in sorted(byname.items(), key=lambda x: -x[1][0])[:20]:
        m('app_expired_credentials', {'app': name}, exp); m('app_credentials_total', {'app': name}, n); m('app_registrations_named', {'app': name}, napps)
    m('apps_need_renewal', {'within': '30d'}, renew30); m('apps_all_credentials_expired', {}, dead)
    m('app_credentials', {'state': 'expired_still_attached'}, stale); m('app_credentials', {'state': 'all'}, total)
    m('apps', {}, len(rows)); m('apps_with_expired_credentials', {}, len(sprawl))

# ------------------------------------------------------------------ FortiGate configuration changes (FortiAnalyzer)
F = envfile('faz.env')
def fortigate():
    ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    tz = ZoneInfo(F.get('FAZ_TZ', 'Europe/London')); adom = F.get('FAZ_LOGIN_ADOM', 'root')
    def rpc(body):
        req = urllib.request.Request(F['FAZ_URL'].rstrip('/') + '/jsonrpc', json.dumps(body).encode(),
                                     headers={'Authorization': f"Bearer {F['FAZ_API_KEY']}", 'Content-Type': 'application/json'})
        return json.load(urllib.request.urlopen(req, context=ctx, timeout=120))
    end = datetime.now(tz); start = end - timedelta(days=7); f = '%Y-%m-%d %H:%M:%S'
    # config changes: Path/Object/Attribute configured (logids 0100044544-0100044547)
    flt = 'logid=="0100044544" or logid=="0100044545" or logid=="0100044546" or logid=="0100044547"'
    r = rpc({'jsonrpc': '2.0', 'id': 1, 'method': 'add', 'params': [{'url': f'/logview/adom/{adom}/logsearch', 'apiver': 3, 'logtype': 'event',
           'device': [{'devid': 'All_FortiGate'}], 'time-order': 'desc', 'time-range': {'start': start.strftime(f), 'end': end.strftime(f)}, 'filter': flt}]})
    tid = (r.get('result') or {}).get('tid')
    if not tid: raise RuntimeError(f'search did not start: {str(r)[:200]}')
    for _ in range(60):
        g = rpc({'jsonrpc': '2.0', 'id': 2, 'method': 'get', 'params': [{'url': f'/logview/adom/{adom}/logsearch/{tid}', 'apiver': 3, 'offset': 0, 'limit': 500}]})
        if (g.get('result') or {}).get('percentage') == 100: break
        time.sleep(2)
    else: raise RuntimeError('search did not finish')
    rows = g['result'].get('data') or []
    if DEBUG and rows: log('first config-change log fields:', sorted(rows[0].keys()))
    def ets(x):
        for k in ('eventtime', 'itime_t'):
            v = x.get(k)
            try:
                v = float(v); return v / 1e9 if v > 1e17 else v / 1e6 if v > 1e14 else v / 1e3 if v > 1e11 else v
            except (TypeError, ValueError): pass
        try: return datetime.strptime(f"{x.get('date')} {x.get('time')}", '%Y-%m-%d %H:%M:%S').replace(tzinfo=tz).timestamp()
        except Exception: return NOW
    by_dev = {}; seen = set(); kept = 0
    for x in rows:
        t = ets(x); dev = x.get('devname', '?')
        d = by_dev.setdefault(dev, [0, 0]); d[1] += 1; d[0] += t > NOW - 86400
        key = (dev, x.get('user'), x.get('cfgpath'), x.get('cfgobj'), x.get('action'))
        if key in seen or kept >= 40: continue
        seen.add(key); kept += 1
        m('fortigate_config_change', {'device': dev, 'user': x.get('user', ''), 'ui': x.get('ui', ''), 'action': x.get('action', ''),
                                      'path': x.get('cfgpath', ''), 'object': x.get('cfgobj', ''), 'attribute': (x.get('cfgattr') or '')[:120]}, t)
    for dev, (n24, n7) in by_dev.items():
        m('fortigate_config_changes', {'device': dev, 'period': '24h'}, n24); m('fortigate_config_changes', {'device': dev, 'period': '7d'}, n7)
    m('fortigate_config_changes_total', {'period': '24h'}, sum(v[0] for v in by_dev.values()))
    m('fortigate_config_changes_total', {'period': '7d'}, sum(v[1] for v in by_dev.values()))

# ------------------------------------------------------------------ run
if E.get('MS_TENANT_ID'):
    try: TOK = graph_token()
    except Exception as x: log('WARN Graph token:', x)
for name, fn, needs in (('roles', roles, TOK), ('mfa', mfa, TOK), ('apps', apps, TOK), ('fortigate_config', fortigate, F.get('FAZ_URL'))):
    if not needs: SEC[name] = 0; log('SKIP', name, '- no credentials'); continue
    try: fn(); SEC[name] = 1
    except PermissionError as x: SEC[name] = 0; log('WARN', name, 'not permitted (add the Graph permission / licence):', x)
    except Exception as x: SEC[name] = 0; log('WARN', name, x)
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
    urllib.request.urlopen(urllib.request.Request(f'{PG}/metrics/job/secextra', data=data, method='PUT' if up else 'POST'), timeout=30)
    log('pushed', len(body), 'series; sections', SEC)
except Exception as x: log('ERROR push failed:', x); sys.exit(1)

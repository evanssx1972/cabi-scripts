#!/usr/bin/env python3
"""iOmart VMware Cloud Director (tenant) -> Pushgateway (job="vcd"). Read-only: only GETs, plus the token exchange.
Env (file /creds/vcd.env, Secret vcd-collector-creds):
   VCD_URL=https://<vcd portal host>   VCD_ORG=<organisation name>   VCD_TOKEN=<API access token>
   optional: VCD_API_VERSION=37.2 (default: highest the server offers)   VCD_VM_METRICS=0 (skip per-VM CPU/memory)
   python3 vcd-metrics.py --debug     print the metrics instead of pushing
   python3 vcd-metrics.py --fields    also print the field names VCD returns (to check what's available)
Covers: Org VDC quota and usage (CPU, memory, storage, per storage policy), vApps, VMs (power, size, CPU/memory use),
edge gateways and their IPsec tunnels, failed/running tasks and audit events."""
import json, os, re, ssl, sys, time, urllib.request, urllib.error, urllib.parse
from datetime import datetime
ENVF = os.environ.get('ENVF', '/creds/vcd.env')
if os.path.exists(ENVF):
    for line in open(ENVF):
        line = line.strip().replace('\r', '')
        if '=' in line and not line.startswith('#'):
            k, v = line.split('=', 1); os.environ.setdefault(k.strip(), v.strip().strip('"'))
URL = os.environ.get('VCD_URL', '').rstrip('/'); ORG = os.environ.get('VCD_ORG', ''); TOKEN = os.environ.get('VCD_TOKEN', '')
# accept the full portal URL (https://host/tenant/<org>/...) in either field
for _v in (URL, ORG):
    _m = re.match(r'(https?://[^/]+)/tenant/([^/?#]+)', _v or '')
    if _m: URL, ORG = _m.group(1), _m.group(2); break
URL = re.sub(r'(https?://[^/]+).*', r'\1', URL)
if not (URL and ORG and TOKEN): raise SystemExit('VCD_URL, VCD_ORG and VCD_TOKEN are needed')
PG = os.environ.get('PUSHGATEWAY_URL', 'http://pushgateway.monitoring.svc:9091')
DEBUG, FIELDS = '--debug' in sys.argv or '--fields' in sys.argv, '--fields' in sys.argv
CTX = ssl.create_default_context()
if os.environ.get('VCD_INSECURE') == '1': CTX.check_hostname = False; CTX.verify_mode = ssl.CERT_NONE
OUT, ERR, VER, BEARER = [], [], None, None
START = time.time()

def log(*a): print(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), *a, file=sys.stderr)
def http(url, data=None, headers=None, method=None, raw=False):
    req = urllib.request.Request(url, data=data, headers=headers or {}, method=method)
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=45) as r:
            body = r.read(); return body.decode('utf-8', 'replace') if raw else json.loads(body or b'{}')
    except urllib.error.HTTPError as e:
        msg = e.read()[:300].decode('utf-8', 'replace')
        ERR.append(f'{url.replace(URL, "")}: HTTP {e.code}'); log('WARN', url.replace(URL, ''), 'HTTP', e.code, msg)
        if e.code == 401: raise SystemExit('VCD rejected the token (HTTP 401) - has it expired or been revoked?')
    except Exception as e:
        ERR.append(f'{url.replace(URL, "")}: {e}'); log('WARN', url.replace(URL, ''), e)
    return None
def api_version():
    if os.environ.get('VCD_API_VERSION'): return os.environ['VCD_API_VERSION']
    xml = http(f'{URL}/api/versions', headers={'Accept': 'application/*+xml'}, raw=True) or ''
    vs = re.findall(r'<VersionInfo[^>]*deprecated="false"[^>]*>\s*<Version>([\d.]+)</Version>', xml) or re.findall(r'<Version>([\d.]+)</Version>', xml)
    if not vs: raise SystemExit('Could not read the API versions from %s/api/versions' % URL)
    return max(vs, key=lambda v: tuple(int(x) for x in v.split('.')))
def login():
    body = urllib.parse.urlencode({'grant_type': 'refresh_token', 'refresh_token': TOKEN}).encode()
    r = http(f'{URL}/oauth/tenant/{urllib.parse.quote(ORG)}/token', data=body, method='POST',
             headers={'Accept': 'application/json', 'Content-Type': 'application/x-www-form-urlencoded'})
    if not r or not r.get('access_token'): raise SystemExit('Token exchange failed - check VCD_URL, VCD_ORG and VCD_TOKEN')
    return r['access_token']
def get(path):
    url = path if path.startswith('http') else f'{URL}{path}'
    acc = f'application/json;version={VER}' if '/cloudapi/' in url else f'application/*+json;version={VER}'
    return http(url, headers={'Accept': acc, 'Authorization': f'Bearer {BEARER}'})
def query(qtype, filt=None, sort=None, limit=5000):
    """Legacy query service, all pages. Returns list of records."""
    out, page = [], 1
    while len(out) < limit:
        p = {'type': qtype, 'format': 'records', 'pageSize': 128, 'page': page}
        if filt: p['filter'] = filt
        if sort: p['sortDesc'] = sort
        r = get('/api/query?' + urllib.parse.urlencode(p))
        if not r: break
        recs = r.get('record') or []
        out += recs
        if FIELDS and page == 1 and recs: log('fields', qtype, sorted(recs[0].keys()))
        if not recs or page * 128 >= int(r.get('total') or 0): break
        page += 1
    return out[:limit]
def cloudapi(path, limit=2000):
    out, page = [], 1
    while len(out) < limit:
        r = get(f'/cloudapi/1.0.0/{path}{"&" if "?" in path else "?"}pageSize=128&page={page}')
        if not r: break
        vals = r.get('values') or []
        out += vals
        if FIELDS and page == 1 and vals: log('fields', path.split('?')[0], sorted(vals[0].keys()))
        if not vals or page >= int(r.get('pageCount') or 1): break
        page += 1
    return out
def esc(v): return str(v if v is not None else '').replace('\\', '\\\\').replace('"', '\\"').replace('\n', ' ')
def m(name, labels, value):
    if value is None or value == '': return
    if isinstance(value, bool): value = int(value)
    try: value = float(value)
    except (TypeError, ValueError): return
    value = int(value) if value.is_integer() else round(value, 3)
    lab = ','.join(f'{k}="{esc(v)}"' for k, v in {'org': ORG, **labels}.items())
    OUT.append(f'vcd_{name}{{{lab}}} {value}')
def ts(s):
    """VCD ISO time (e.g. 2026-12-03T10:15:02.123+00:00 or ...Z) -> epoch seconds"""
    if not s: return None
    try: return int(datetime.fromisoformat(re.sub(r'\.\d+', '', s).replace('Z', '+00:00')).timestamp())
    except Exception: return None

def collect():
    # ---- Org VDCs: quota and usage
    vdcs = query('orgVdc'); vdc_by_href = {}
    for v in vdcs:
        n = v.get('name', ''); vdc_by_href[v.get('href', '')] = n; L = {'vdc': n}
        m('vdc_info', {**L, 'allocation': v.get('allocationModel', ''), 'status': v.get('status', ''), 'provider_vdc': v.get('providerVdcName', '')}, 1)
        m('vdc_enabled', L, v.get('isEnabled'))
        for src, dst in [('cpuUsedMhz', 'cpu_used_mhz'), ('cpuLimitMhz', 'cpu_limit_mhz'), ('cpuAllocationMhz', 'cpu_allocated_mhz'),
                         ('cpuReservedMhz', 'cpu_reserved_mhz'), ('memoryUsedMB', 'memory_used_mb'), ('memoryLimitMB', 'memory_limit_mb'),
                         ('memoryAllocationMB', 'memory_allocated_mb'), ('memoryReservedMB', 'memory_reserved_mb'),
                         ('storageUsedMB', 'storage_used_mb'), ('storageLimitMB', 'storage_limit_mb'),
                         ('numberOfVMs', 'vms'), ('numberOfRunningVMs', 'vms_running'), ('numberOfVApps', 'vapps')]:
            m('vdc_' + dst, L, v.get(src))
    for s in query('orgVdcStorageProfile'):
        L = {'vdc': s.get('vdcName', ''), 'policy': s.get('name', '')}
        m('storage_policy_used_mb', L, s.get('storageUsedMB')); m('storage_policy_limit_mb', L, s.get('storageLimitMB'))
        m('storage_policy_enabled', L, s.get('isEnabled'))
    # ---- vApps
    for a in query('vApp'):
        L = {'vapp': a.get('name', ''), 'vdc': a.get('vdcName', '')}
        m('vapp_info', {**L, 'status': a.get('status', '')}, 1)
        m('vapp_vms', L, a.get('numberOfVMs'))
        m('vapp_powered_on', L, 1 if a.get('status') == 'POWERED_ON' else 0)
    # ---- VMs
    vms = query('vm', filt='isVAppTemplate==false')
    for v in vms:
        vdc = vdc_by_href.get(v.get('vdc', ''), v.get('vdcName', ''))
        L = {'vm': v.get('name', ''), 'vapp': v.get('containerName', ''), 'vdc': vdc}
        m('vm_info', {**L, 'status': v.get('status', ''), 'os': v.get('guestOs', ''), 'ip': v.get('ipAddress', ''),
                      'hw_version': v.get('hardwareVersion', ''), 'tools': v.get('vmToolsVersion', '')}, 1)
        m('vm_powered_on', L, 1 if v.get('status') == 'POWERED_ON' else 0)
        m('vm_cpus', L, v.get('numberOfCpus')); m('vm_memory_mb', L, v.get('memoryMB'))
        m('vm_storage_mb', L, v.get('totalStorageAllocatedMb'))
        m('vm_snapshot', L, 1 if v.get('snapshot') or v.get('hasSnapshot') else 0)
    # per-VM current CPU / memory / disk (one call per powered-on VM; stops early if the run gets long)
    if os.environ.get('VCD_VM_METRICS', '1') != '0':
        for v in vms:
            if v.get('status') != 'POWERED_ON' or not v.get('href'): continue
            if time.time() - START > 150: ERR.append('vm metrics: time limit, rest skipped'); break
            r = get(v['href'].rstrip('/') + '/metrics/current') or {}
            L = {'vm': v.get('name', ''), 'vapp': v.get('containerName', '')}
            for x in r.get('metric') or []:
                if x.get('name'): m('vm_metric', {**L, 'metric': x['name'], 'unit': x.get('unit', '')}, x.get('value'))
            if FIELDS and r.get('metric'): log('vm metric names', sorted(x.get('name') for x in r['metric']))
    # ---- Edge gateways + IPsec
    status = {e.get('name'): e for e in query('edgeGateway')}
    for g in cloudapi('edgeGateways'):
        n = g.get('name', ''); q = status.get(n, {})
        vdc = (g.get('orgVdc') or {}).get('name', '') or q.get('vdcName', '')
        st = q.get('gatewayStatus') or g.get('status') or ''
        L = {'edge': n, 'vdc': vdc}
        m('edge_info', {**L, 'status': st, 'ha': q.get('haStatus', '')}, 1)
        m('edge_up', L, 1 if str(st).upper() in ('READY', 'REALIZED', 'UP', 'NORMAL') else 0)
        gid = g.get('id')
        if not gid: continue
        for t in cloudapi(f'edgeGateways/{gid}/ipsec/tunnels'):
            TL = {'edge': n, 'tunnel': t.get('name', ''), 'remote': (t.get('remoteEndpoint') or {}).get('remoteAddress', '')}
            m('ipsec_enabled', TL, t.get('enabled'))
            s = get(f'/cloudapi/1.0.0/edgeGateways/{gid}/ipsec/tunnels/{t.get("id")}/status')
            if s is not None:
                txt = json.dumps(s).upper()
                if FIELDS: log('ipsec status sample', txt[:400])
                m('ipsec_tunnel_up', TL, 1 if '"UP"' in txt and '"DOWN"' not in txt else 0)
    # ---- Tasks (failed in last 24h, running now)
    since = time.strftime('%Y-%m-%dT%H:%M:%S.000Z', time.gmtime(time.time() - 86400))
    failed = query('task', filt=f'status==error;startDate=ge={since}', sort='startDate', limit=200)
    m('tasks_failed_24h', {}, len(failed))
    for t in failed[:50]:
        m('task_failed_timestamp', {'task': t.get('operationFull') or t.get('name', ''), 'object': t.get('objectName', ''),
                                    'owner': t.get('ownerName', ''), 'details': (t.get('details') or '')[:200]}, ts(t.get('startDate')))
    m('tasks_running', {}, len(query('task', filt='status==running', limit=500)))
    # ---- Audit trail (events, last 24h) - needs the "View audit log" right; skipped quietly if not allowed
    ev = cloudapi('auditTrail?filter=' + urllib.parse.quote(f'timestamp=ge={since}') + '&sortDesc=timestamp', limit=1000)
    by = {}
    for e in ev:
        k = (e.get('eventType', ''), e.get('eventStatus', ''))
        by[k] = by.get(k, 0) + 1
    for (t, s), n in by.items(): m('audit_events_24h', {'event_type': t, 'event_status': s}, n)
    for e in [x for x in ev if str(x.get('eventStatus', '')).upper() == 'FAILURE'][:30]:
        m('audit_failure_timestamp', {'event_type': e.get('eventType', ''), 'user': (e.get('owner') or {}).get('name', ''),
                                      'object': (e.get('entity') or {}).get('name', '')}, ts(e.get('timestamp')))

def push(fail=False):
    up = 0 if fail or not OUT else 1
    m('up', {}, up); m('collector_last_run_timestamp', {}, int(time.time())); m('collector_errors', {}, len(ERR))
    if VER: m('api_version_info', {'version': VER}, 1)
    seen, body = set(), []
    for l in OUT:
        k = l.rsplit(' ', 1)[0]
        if k not in seen: seen.add(k); body.append(l)
    data = ('\n'.join(body) + '\n').encode()
    if DEBUG:
        if not FIELDS: print(data.decode())
        log(len(body), 'series; errors:', ERR or 'none'); return 0
    req = urllib.request.Request(f'{PG}/metrics/job/vcd/org/{urllib.parse.quote(ORG)}', data=data, method='PUT' if up else 'POST')
    try: urllib.request.urlopen(req, timeout=30); log('pushed', len(body), 'series; errors:', ERR or 'none')
    except Exception as e: log('ERROR push failed:', e); return 1
    return 0

if __name__ == '__main__':
    try:
        VER = api_version(); log('API version', VER)
        BEARER = login(); collect(); sys.exit(push())
    except SystemExit as e:
        if e.code not in (0, None) and not isinstance(e.code, int): log('ERROR', e.code); OUT.clear(); push(fail=True); sys.exit(1)
        raise
    except Exception as e:
        log('ERROR', repr(e)); OUT.clear(); push(fail=True); sys.exit(1)

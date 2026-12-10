#!/usr/bin/env python3
"""Server estate - one list of every CABI server from every tool that knows about it. Read-only.

Re-uses the loaders in laptop-estate.py (same folder) for AD, PDQ Connect, Xensam and Trend Vision One, and adds:
  heimdal   Heimdal Dashboard API 2.0 - agent check-in + missing Microsoft updates     heimdal.env
  vcenter   VMware VMs and ESXi hosts (vmware-exporter metrics, read from Prometheus)
  hyperv    Hyper-V hosts and their VMs over WinRM (pywinrm, NTLM)                       hyperv.env
  azure     Azure VMs + Azure Arc servers (Resource Graph, Grafana-Security app)        mssecurity.env (or azure.env)
  linux     Linux server list (one host per line, optional ',OS')                       linux-hosts.txt
  wexp      windows_exporter (Prometheus: up, OS build, pending updates, reboot pending)
  wug       WhatsUp Gold device status (Prometheus, job="whatsupgold")      - enrichment only
  nessus    latest Nessus scan per host (Prometheus, job="nessus")          - enrichment only
Every server must have: Trend agent, Heimdal agent, and monitoring (windows_exporter or WhatsUp Gold).

  python3 server-estate.py --discover | --debug | --csv servers.csv | --fixtures DIR
Runs hourly as CronJob monitoring/server-collector -> Pushgateway job="servers".
"""
import csv, importlib.util, json, os, re, sys, time, urllib.parse
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location('le', os.path.join(HERE, 'laptop-estate.py'))
le = importlib.util.module_from_spec(_spec); _spec.loader.exec_module(le)

http, rec, pick, to_ts, norm_host, norm_serial, norm_user, os_build, envfile, log = (le.http, le.rec, le.pick, le.to_ts, le.norm_host, le.norm_serial,
                                                                                     le.norm_user, le.os_build, le.envfile, le.log)
FIX, DEBUG, DISCOVER, CSVOUT, NOW, DAY = le.FIX, le.DEBUG, le.DISCOVER, le.CSVOUT, le.NOW, le.DAY
PG = le.PG
S = envfile('servers.env')


def setting(k, d=''): return os.environ.get(k, S.get(k, d))


ACTIVE_DAYS = int(setting('SERVER_ACTIVE_DAYS', '14'))          # servers should check in all the time; AD lastLogon lags up to 14 days
DORMANT_DAYS = int(setting('SERVER_DORMANT_DAYS', '60'))
REPLACE_YEARS = float(setting('SERVER_REPLACE_YEARS', '5'))
REQUIRED = [x.strip() for x in setting('SERVER_REQUIRED', 'trend,heimdal,monitoring').split(',') if x.strip()]
PROM = setting('PROM_URL', 'http://prom-stack-kube-prometheus-prometheus.monitoring.svc:9090').rstrip('/')
SOURCES = ['ad', 'pdq', 'xensam', 'trend', 'heimdal', 'wexp', 'wug', 'vcenter', 'hyperv', 'azure', 'linux', 'nessus']
LABEL = {'ad': 'AD', 'pdq': 'PDQ', 'xensam': 'Xensam', 'trend': 'Trend', 'heimdal': 'Heimdal', 'wexp': 'windows_exporter', 'wug': 'WhatsUp Gold',
         'vcenter': 'vCenter', 'hyperv': 'Hyper-V', 'azure': 'Azure', 'linux': 'Linux list', 'nessus': 'Nessus', 'monitoring': 'Monitoring'}
ENRICH_ONLY = {'wug', 'nessus'}                                     # these also see network devices / laptops - they never create a server on their own
AGENTS = ['pdq', 'xensam', 'trend', 'heimdal', 'wexp']

# AD: servers instead of workstations
_orig_envfile = le.envfile


def _envfile(name):
    d = _orig_envfile(name)
    if name == 'ad.env':
        d = dict(d); d['AD_COMPUTER_FILTER'] = d.get('AD_SERVER_FILTER', '(&(objectCategory=computer)(|(operatingSystem=*Server*)(operatingSystem=*Linux*)(operatingSystem=*Ubuntu*)(operatingSystem=*Red Hat*)))')
        d['AD_USER_FILTER'] = '(&(objectCategory=person)(objectClass=user)(sAMAccountName=svc-grafana))'    # users not needed here
    return d


le.envfile = _envfile


def vm_name(n):
    """'HQ-APP001 (old copy)' / 'hq-app001.cabi.org' -> 'HQ-APP001'"""
    return norm_host(re.split(r'[\s(\[]', str(n or '').strip())[0])


# ------------------------------------------------------------------ Prometheus (vCenter, windows_exporter, WUG, Nessus)
def prom(key, q):
    if FIX:
        f = le.fixture('prom')
        return [(r.get('metric', {}), float(r.get('value', [0, 0])[1])) for r in f.get(key, [])]
    st, r = http(f'{PROM}/api/v1/query?query=' + urllib.parse.quote(q), timeout=60)
    if st != 200 or not isinstance(r, dict) or r.get('status') != 'success': raise RuntimeError(f'Prometheus {key} HTTP {st} {str(r)[:150]}')
    return [(x['metric'], float(x['value'][1])) for x in r['data']['result']]


def load_vcenter():
    out = []
    vms = prom('vm', 'max by (vm_name, host_name, dc_name, cluster_name) (vmware_vm_power_state)')
    hosts = prom('host', 'max by (host_name, dc_name, cluster_name) (vmware_host_power_state)')
    if not vms and not hosts: raise RuntimeError('no vmware_vm_power_state metrics (vmware-exporter not scraped?)')
    for m, v in vms:
        out.append(rec('vcenter', host=vm_name(m.get('vm_name')), last_seen=NOW if v == 1 else 0, location=m.get('dc_name', ''),
                       extra={'platform': 'VMware VM', 'hypervisor': m.get('host_name', ''), 'power': 'on' if v == 1 else 'off', 'cluster': m.get('cluster_name', '')}))
    for m, v in hosts:
        out.append(rec('vcenter', host=vm_name(m.get('host_name')), os='VMware ESXi', last_seen=NOW if v == 1 else 0, location=m.get('dc_name', ''),
                       extra={'platform': 'ESXi host', 'power': 'on' if v == 1 else 'off', 'cluster': m.get('cluster_name', ''), 'physical': True}))
    le.discover('vcenter', [m for m, _ in vms + hosts])
    return out, len(out)


WEXP = {}


def load_wexp():
    up = prom('wexp_up', 'max by (instance) (up{job="windows"})')
    if not up: raise RuntimeError('no up{job="windows"} series')
    osinfo = {m.get('instance'): m for m, _ in prom('wexp_os', 'max by (instance, product, version, build_number) (windows_os_info{job="windows"})')}
    pend = {}
    for m, v in prom('wexp_pending', 'count by (instance, severity) (windows_update_pending_info{job="windows"})'):
        pend.setdefault(m.get('instance'), {})[m.get('severity', '')] = int(v)
    reboot = {m.get('instance'): v for m, v in prom('wexp_reboot', 'max by (instance) (cabi_reboot_pending_any{job="windows"})')}
    out = []
    for m, v in up:
        i = m.get('instance', ''); o = osinfo.get(i, {})
        p = pend.get(i, {})
        out.append(rec('wexp', host=i.split(':')[0], os=o.get('product', ''), last_seen=NOW if v == 1 else 0,
                       extra={'wexp_up': int(v), 'wexp_build': int(o.get('build_number') or 0) if str(o.get('build_number', '')).isdigit() else 0,
                              'wexp_crit': p.get('Critical', 0) + p.get('Important', 0), 'wexp_pending': sum(p.values()), 'wexp_reboot': reboot.get(i, 0) == 1}))
    le.discover('wexp', [m for m, _ in up])
    return out, len(out)


def load_wug():
    devs = prom('wug', 'max by (name, host, address, os) (wug_device_status)')
    if not devs: raise RuntimeError('no wug_device_status series')
    out = [rec('wug', host=vm_name(m.get('host') or m.get('name')), os=m.get('os', '') if m.get('os') != 'Not set' else '', ip=m.get('address', ''),
               last_seen=NOW if v in (0, 1, 3) else 0, extra={'wug_status': int(v)}) for m, v in devs]
    le.discover('wug', [m for m, _ in devs])
    return out, len(out)


def load_nessus():
    last = prom('nessus_last', 'max by (host) (nessus_host_last_scan_timestamp)')
    if not last: raise RuntimeError('no nessus_host_last_scan_timestamp series')
    sev = {}
    for m, v in prom('nessus_sev', 'max by (host, severity) (nessus_host_findings{severity=~"critical|high"})'):
        sev.setdefault(m.get('host'), {})[m.get('severity')] = int(v)
    kev = {m.get('host'): int(v) for m, v in prom('nessus_kev', 'max by (host) (nessus_host_kev_findings)')}
    eol = {m.get('host'): int(v) for m, v in prom('nessus_eol', 'max by (host) (nessus_host_eol_findings)')}
    out = [rec('nessus', host=vm_name(m.get('host')), last_seen=v,
               extra={'n_crit': sev.get(m.get('host'), {}).get('critical', 0), 'n_high': sev.get(m.get('host'), {}).get('high', 0),
                      'n_kev': kev.get(m.get('host'), 0), 'n_eol': eol.get(m.get('host'), 0)}) for m, v in last]
    le.discover('nessus', [m for m, _ in last])
    return out, len(out)


# ------------------------------------------------------------------ Heimdal
def load_heimdal():
    e = envfile('heimdal.env')
    if FIX:
        f = le.fixture('heimdal'); clients, ups = f.get('clients', []), f.get('updates', [])
    else:
        if not e.get('HEIMDAL_API_KEY'): raise RuntimeError('heimdal.env not set up (HEIMDAL_API_KEY, HEIMDAL_CUSTOMER_ID)')
        base = e.get('HEIMDAL_URL', 'https://dashboard.heimdalsecurity.com/api/heimdalapi/2.0').rstrip('/')
        h = {'Authorization': f"Bearer {e['HEIMDAL_API_KEY']}"}
        cid = e['HEIMDAL_CUSTOMER_ID']

        def pages(path, extra=''):
            items, page = [], 1
            while page < 50:
                st, r = http(f'{base}/{path}?customerId={cid}&pageNumber={page}&pageSize=1000{extra}', headers=h, timeout=120)
                if st != 200: raise RuntimeError(f'Heimdal {path} HTTP {st} {str(r)[:250]}' + (" (is this cluster's public IP trusted in Heimdal?)" if st in (401, 403) else ''))
                data = r if isinstance(r, list) else next((r[k] for k in ('data', 'items', 'results', 'value', 'activeClients') if isinstance(r, dict) and isinstance(r.get(k), list)), [])
                items += data
                total = int(r.get('totalCount') or 0) if isinstance(r, dict) else 0
                if len(data) < 1000 or (total and len(items) >= total): break
                page += 1; time.sleep(7)                               # 10 requests / minute / endpoint
            return items
        clients = pages('activeclients')
        start = datetime.fromtimestamp(NOW - 90 * DAY, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        end = datetime.fromtimestamp(NOW, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
        try: ups = pages('microsoftUpdates', f'&windowsUpdateStatus=notinstalled&startDate={start}&endDate={end}')
        except RuntimeError as x: log('WARN heimdal updates:', x); ups = []
    miss = {}
    for u in ups:
        cid_ = str(pick(u, 'clientInfoId'))
        sevr = str(pick(u, 'severity')).lower()
        d = miss.setdefault(cid_, {'crit': 0, 'other': 0, 'oldest': 0})
        if sevr in ('critical', 'important'):
            d['crit'] += 1
            t = to_ts(pick(u, 'releaseDate', 'timestamp'))
            if t and (not d['oldest'] or t < d['oldest']): d['oldest'] = t
        else: d['other'] += 1
    le.discover('heimdal', clients, f' clients, {len(ups)} missing updates')
    out = []
    for c in clients:
        cid_ = str(pick(c, 'clientInfoId', 'id'))
        mm = miss.get(cid_, {})
        out.append(rec('heimdal', host=pick(c, 'hostname', 'hostName', 'computerName', 'name'), os=pick(c, 'operatingSystem', 'os'),
                       last_seen=to_ts(pick(c, 'lastSeen', 'lastSeenDate', 'lastActivity')), ip=pick(c, 'ipAddress', 'ip'),
                       extra={'heimdal_ver': str(pick(c, 'version', 'agentVersion')), 'heimdal_status': str(pick(c, 'status')),
                              'heimdal_type': str(pick(c, 'machineType')), 'heimdal_policy': str(pick(c, 'currentGroupPolicy')),
                              'heimdal_crit': mm.get('crit', 0), 'heimdal_oldest': mm.get('oldest', 0), 'heimdal_other': mm.get('other', 0),
                              'heimdal_updates_read': bool(ups) or FIX is not None}))
    return out, len(clients)


# ------------------------------------------------------------------ Hyper-V
HV_PS = r"""$ErrorActionPreference='Stop'; $h=$env:COMPUTERNAME
$vms=@(Get-VM | ForEach-Object { [pscustomobject]@{name=$_.Name; state="$($_.State)"; host=$h; uptime=[int]$_.Uptime.TotalSeconds} })
$os=(Get-CimInstance Win32_OperatingSystem).Caption; $cs=Get-CimInstance Win32_ComputerSystem; $bios=Get-CimInstance Win32_BIOS
[pscustomobject]@{host=$h; os=$os; model=$cs.Model; manufacturer=$cs.Manufacturer; serial=$bios.SerialNumber; vms=$vms} | ConvertTo-Json -Depth 4 -Compress"""


def load_hyperv():
    e = envfile('hyperv.env')
    if FIX: results = le.fixture('hyperv')
    else:
        hosts = [x.strip() for x in e.get('HYPERV_HOSTS', '').split(',') if x.strip()]
        if not hosts: raise RuntimeError('hyperv.env not set up (HYPERV_HOSTS, HV_USER, HV_PASSWORD)')
        import winrm
        results = []
        for hst in hosts:
            try:
                sess = winrm.Session(f"http://{hst}:5985/wsman", auth=(e['HV_USER'], e['HV_PASSWORD']), transport='ntlm', server_cert_validation='ignore')
                r = sess.run_ps(HV_PS)
                if r.status_code != 0: raise RuntimeError(r.std_err.decode(errors='replace')[:200])
                results.append(json.loads(r.std_out.decode(errors='replace')))
            except Exception as x: log('WARN hyper-v', hst, x)
        if not results: raise RuntimeError('no Hyper-V host answered (WinRM 5985 from the K8s nodes? account in Hyper-V Administrators / Remote Management Users?)')
    out = []
    for h in results:
        out.append(rec('hyperv', host=h.get('host'), os=h.get('os', ''), model=h.get('model', ''), manufacturer=h.get('manufacturer', ''), serial=h.get('serial', ''),
                       last_seen=NOW, extra={'platform': 'Hyper-V host', 'power': 'on', 'physical': True}))
        vms = h.get('vms') or []
        for v in (vms if isinstance(vms, list) else [vms]):
            on = str(v.get('state', '')).lower() == 'running'
            out.append(rec('hyperv', host=vm_name(v.get('name')), last_seen=NOW if on else 0,
                           extra={'platform': 'Hyper-V VM', 'hypervisor': h.get('host', ''), 'power': 'on' if on else 'off'}))
    le.discover('hyperv', results)
    return out, len(out)


# ------------------------------------------------------------------ Azure (Resource Graph)
AZ_Q = """Resources
| where type =~ 'microsoft.compute/virtualmachines' or type =~ 'microsoft.hybridcompute/machines'
| project name, type, location, resourceGroup, subscriptionId,
  computerName = coalesce(tostring(properties.osProfile.computerName), tostring(properties.osName), name),
  os = coalesce(tostring(properties.storageProfile.imageReference.offer), tostring(properties.osSku), tostring(properties.storageProfile.osDisk.osType), tostring(properties.osType)),
  osver = coalesce(tostring(properties.storageProfile.imageReference.sku), tostring(properties.osVersion)),
  power = coalesce(tostring(properties.extended.instanceView.powerState.code), tostring(properties.status)),
  lastSeen = tostring(properties.lastStatusChange)"""


def load_azure():
    e = envfile('azure.env') or envfile('mssecurity.env')
    if FIX: rows = le.fixture('azure')
    else:
        if not e.get('MS_TENANT_ID'): raise RuntimeError('no azure.env / mssecurity.env')
        st, r = http(f"https://login.microsoftonline.com/{e['MS_TENANT_ID']}/oauth2/v2.0/token", method='POST',
                     data=urllib.parse.urlencode({'grant_type': 'client_credentials', 'client_id': e['MS_CLIENT_ID'], 'client_secret': e['MS_CLIENT_SECRET'],
                                                  'scope': 'https://management.azure.com/.default'}), headers={'Content-Type': 'application/x-www-form-urlencoded'})
        if st != 200: raise RuntimeError(f'Azure token HTTP {st}')
        h = {'Authorization': 'Bearer ' + r['access_token']}
        rows, skip = [], None
        while True:
            body = {'query': AZ_Q, 'options': {'resultFormat': 'objectArray', '$top': 1000, **({'$skipToken': skip} if skip else {})}}
            st, r = http('https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01', data=body, method='POST', headers=h)
            if st != 200: raise RuntimeError(f'Resource Graph HTTP {st} {str(r)[:200]} (give the app Reader on the subscriptions)')
            rows += r.get('data', []); skip = r.get('$skipToken')
            if not skip: break
    le.discover('azure', rows)
    out = []
    for a in rows:
        arc = 'hybridcompute' in str(a.get('type', '')).lower()
        on = arc and str(a.get('power', '')).lower() == 'connected' or 'running' in str(a.get('power', '')).lower()
        out.append(rec('azure', host=vm_name(a.get('computerName') or a.get('name')), os=f"{a.get('os', '')} {a.get('osver', '')}".strip(),
                       last_seen=NOW if on else to_ts(a.get('lastSeen')), location=f"Azure {a.get('location', '')}",
                       extra={'platform': 'Azure Arc server' if arc else 'Azure VM', 'power': 'on' if on else 'off', 'az_rg': a.get('resourceGroup', '')}))
    return out, len(out)


def load_linux():
    p = os.path.join(le.CRED, 'linux-hosts.txt') if not FIX else os.path.join(FIX, 'linux-hosts.txt')
    if not os.path.exists(p): raise RuntimeError('no linux-hosts.txt')
    out = []
    for line in open(p, encoding='utf-8-sig'):
        line = line.split('#')[0].strip()
        if not line: continue
        host, _, os_ = line.partition(',')
        out.append(rec('linux', host=vm_name(host.split('@')[-1]), os=os_.strip() or 'Linux', extra={'linux': True}))
    return out, len(out)


# ------------------------------------------------------------------ OS support
WIN_SRV = [(r'2025', 26100, '2034-10-10'), (r'2022', 20348, '2031-10-14'), (r'2019', 17763, '2029-01-09'), (r'2016', 14393, '2027-01-12'),
           (r'2012 R2', 9600, '2023-10-10'), (r'2012', 9200, '2023-10-10'), (r'2008', 7601, '2020-01-14')]
LINUX_EOS = [(r'ubuntu.*?24\.04', '2029-05-31'), (r'ubuntu.*?22\.04', '2027-06-01'), (r'ubuntu.*?20\.04', '2025-05-31'), (r'ubuntu.*?18\.04', '2023-05-31'),
             (r'(red hat|rhel).*?\b9\b', '2032-05-31'), (r'(red hat|rhel).*?\b8\b', '2029-05-31'), (r'(red hat|rhel|centos).*?\b7\b', '2024-06-30'),
             (r'debian.*?\b12\b', '2028-06-30'), (r'debian.*?\b11\b', '2026-08-31'), (r'debian.*?\b10\b', '2024-06-30'), (r'esxi.*?\b7\b', '2025-10-02'), (r'esxi.*?\b8\b', '2027-10-11')]
for part in setting('SERVER_EOS_EXTRA', '').split(';'):                   # "regex=YYYY-MM-DD;..."
    if '=' in part: LINUX_EOS.insert(0, (part.split('=')[0].strip(), part.split('=')[1].strip()))


def build4(v):
    """also old 4-digit builds: '6.3 (9600)', '6.3.9600', '10.0.14393.123', '10.0 (17763)'"""
    m_ = re.search(r'(?:\d+\.\d+\.|\(\s*(?:build\s*)?)(\d{4,5})', str(v or ''), re.I)
    return int(m_.group(1)) if m_ else 0


def dt(s): return datetime.strptime(s, '%Y-%m-%d').replace(tzinfo=timezone.utc).timestamp()


def os_support(os_text, build):
    o = (os_text or '').lower()
    if 'windows' in o or build in {b for _, b, _ in WIN_SRV}:
        for pat, b, eos in WIN_SRV:
            if (pat.lower() in o and 'server' in o) or build == b:
                name = f"Windows Server {pat}"
                return name, ('yes' if dt(eos) > NOW else 'no'), dt(eos)
        return (os_text or 'Windows')[:40], 'unknown', 0
    for pat, eos in LINUX_EOS:
        if re.search(pat, o): return os_text[:40], ('yes' if dt(eos) > NOW else 'no'), dt(eos)
    return (os_text or 'Unknown')[:40], 'unknown', 0


# ------------------------------------------------------------------ main
def main():
    SEC, RAW, records = {}, {}, []
    loaders = (('ad', le.load_ad), ('pdq', le.load_pdq), ('xensam', le.load_xensam), ('trend', le.load_trend), ('heimdal', load_heimdal),
               ('wexp', load_wexp), ('wug', load_wug), ('vcenter', load_vcenter), ('hyperv', load_hyperv), ('azure', load_azure),
               ('linux', load_linux), ('nessus', load_nessus))
    for src, fn in loaders:
        try:
            rs, n = fn()
            for r in rs: r['source'] = src
            records += rs; RAW[src] = n; SEC[src] = 1; log(f'{src}: {n} records')
        except Exception as x:
            SEC[src] = 0; log(f'WARN {src} skipped: {x}')
            if DISCOVER: le.DISC[src] = f'FAILED: {x}'
    if DISCOVER:
        for s in SOURCES: print(f'== {s}: {le.DISC.get(s, "not run")}')
        return

    # ---- join on hostname + serial (VM serials are not unique enough - only physical-looking serials join)
    parent = list(range(len(records)))

    def find(i):
        while parent[i] != i: parent[i] = parent[parent[i]]; i = parent[i]
        return i
    seen = {}
    for i, r in enumerate(records):
        keys = [('h', r['host'])] if r['host'] else []
        if r['serial'] and not re.match(r'(?i)^(VMWARE|\d{4}-\d{4})', r['serial']): keys.append(('s', r['serial']))
        for k in keys:
            if k in seen: parent[find(i)] = find(seen[k])
            else: seen[k] = i
    groups = {}
    for i, r in enumerate(records):
        if r['host'] or r['serial']: groups.setdefault(find(i), []).append(r)

    servers = []
    for recs in groups.values():
        by = {s: [r for r in recs if r['source'] == s] for s in SOURCES}
        if all(r['source'] in ENRICH_ONLY for r in recs): continue
        best = lambda f, order: next((r.get(f) for s in order for r in sorted(by[s], key=lambda r: -r['last_seen']) if r.get(f)), '')
        cands = [r['os'] for r in by['wexp'] + by['ad']] + [r.get('pdq_osname', '') for r in by['pdq']] + \
                [r['os'] for s_ in ('heimdal', 'xensam', 'trend', 'hyperv', 'azure', 'linux', 'vcenter', 'wug') for r in by[s_]]
        os_text = next((o for o in cands if o and re.search(r'(?i)windows|linux|ubuntu|red hat|rhel|centos|debian|suse|esxi', o)), '') or next((o for o in cands if o), '')
        builds = [r.get(k) for r in recs for k in ('wexp_build', 'pdq_build') if r.get(k)] + [build4(r['os']) for r in by['ad'] + by['pdq']] + \
                 [build4(r.get('ad_osver')) for r in by['ad']]
        build = next((b for b in builds if b), 0)
        is_server_os = bool(re.search(r'(?i)server|linux|ubuntu|red hat|rhel|centos|debian|suse|esxi', os_text))
        is_client_os = bool(re.search(r'(?i)windows (10|11)\b', os_text)) and not is_server_os
        xv = next((r for r in by['xensam'] if r.get('xensam_virtual') is not None), {})
        x_platform = ('Hyper-V host' if xv.get('xensam_host') and 'hyper' in xv.get('xensam_hypervisor', '').lower() else 'ESXi host' if xv.get('xensam_host') else
                      (f"{'VMware' if 'vmware' in xv.get('xensam_hypervisor', '').lower() else 'Hyper-V' if 'hyper' in xv.get('xensam_hypervisor', '').lower() else 'Virtual'} VM" if xv.get('xensam_virtual') else
                       ('Physical' if xv else ''))) if xv else ''
        platform = best('platform', ['vcenter', 'hyperv', 'azure']) or x_platform or \
            ('Physical' if re.search(r'(?i)poweredge|proliant|thinksystem|primergy', best('model', ['pdq', 'xensam', 'hyperv'])) else '')
        if platform in ('Physical', 'Hyper-V host', 'ESXi host'):
            for r in recs: r.setdefault('physical', True)
        if is_client_os: continue                                         # Windows 10/11 VMs (VDI, test) belong to the laptop/desktop estate
        if not is_server_os and not (by['vcenter'] or by['hyperv'] or by['azure'] or by['linux'] or by['wexp'] or
                                     any(r.get('chassis') == 'server/virtual' for r in by['xensam']) or
                                     any(re.search(r'(?i)rack|blade', r.get('chassis', '')) for r in by['pdq']) or
                                     any(r.get('trend_type') == 'server' for r in by['trend']) or
                                     any(re.search(r'(?i)server', r.get('heimdal_type', '')) for r in by['heimdal'])):
            continue
        host = best('host', ['ad', 'wexp', 'pdq', 'heimdal', 'trend', 'xensam', 'vcenter', 'hyperv', 'azure', 'linux', 'wug', 'nessus'])
        d = {'host': host, 'records': recs, 'by': by, 'os': os_text, 'build': build}
        d['in'] = {s: bool(by[s]) for s in SOURCES}
        d['seen'] = {s: max([r['last_seen'] for r in by[s]] or [0]) for s in SOURCES}
        d['platform'] = platform or ('Physical / unknown' if not d['in']['azure'] else 'Azure VM')
        d['hypervisor'] = best('hypervisor', ['vcenter', 'hyperv']) or (xv.get('xensam_hypervisor', '') if xv.get('xensam_virtual') else '')
        powers = [r.get('power') for r in by['vcenter'] + by['hyperv'] + by['azure'] if r.get('power')]
        d['power'] = 'on' if 'on' in powers else ('off' if powers else '')
        live = [d['seen'][s] for s in AGENTS + ['vcenter', 'hyperv', 'azure', 'ad']]
        d['last_seen'] = max(live or [0])
        age = NOW - d['last_seen'] if d['last_seen'] else None
        if d['power'] == 'off' and (age is None or age > ACTIVE_DAYS * DAY): d['status'] = 'Powered off'
        elif age is None: d['status'] = 'Not seen'
        else: d['status'] = 'Active' if age <= ACTIVE_DAYS * DAY else 'Stale' if age <= DORMANT_DAYS * DAY else 'Dormant'
        d['os_name'], d['os_supported'], d['os_eos'] = os_support(os_text, build)
        d['linux'] = bool(re.search(r'(?i)linux|ubuntu|red hat|rhel|centos|debian|suse', os_text)) or d['in']['linux']
        d['physical'] = any(r.get('physical') for r in recs) or d['platform'] == 'Physical'
        # where
        pre = host.split('-')[0] if '-' in host else ''
        d['location'] = (best('location', ['vcenter', 'azure', 'ad']) or le.NAME_PREFIX.get(pre, '') or (f'{pre} (site code)' if re.fullmatch(r'[A-Z]{2,3}', pre) else '') or 'Unknown')
        d['model'] = best('model', ['pdq', 'xensam', 'hyperv'])
        d['serial'] = best('serial', ['pdq', 'xensam', 'hyperv', 'trend']) if d['physical'] else ''
        servers.append(d)

    # ---- required agents
    for d in servers:
        ag = {}
        for a in REQUIRED:
            if a == 'monitoring':
                if not SEC.get('wexp') and not SEC.get('wug'): ag[a] = 'unknown'
                elif any(r.get('wexp_up') == 1 for r in d['by']['wexp']) or any(r.get('wug_status') in (0, 1, 3) for r in d['by']['wug']): ag[a] = 'ok'
                elif d['in']['wexp'] or d['in']['wug']: ag[a] = 'silent'
                else: ag[a] = 'missing'
            elif not SEC.get(a): ag[a] = 'unknown'
            elif not d['in'][a]: ag[a] = 'missing'
            elif d['seen'][a] > NOW - 7 * DAY: ag[a] = 'ok'
            else: ag[a] = 'silent'
        if d['platform'].startswith('ESXi'):                     # agents cannot be installed on ESXi
            for a in ('trend', 'heimdal'): ag[a] = 'n/a'
        if d['linux'] and 'heimdal' in ag and ag['heimdal'] == 'missing' and setting('HEIMDAL_LINUX', 'yes') != 'yes': ag['heimdal'] = 'n/a'
        d['agents'] = ag

    # ---- patching, issues, actions
    for d in servers:
        active = d['status'] == 'Active'
        hc = max([r.get('heimdal_crit', 0) for r in d['by']['heimdal']] or [0])
        ho = min([r.get('heimdal_oldest', 0) for r in d['by']['heimdal'] if r.get('heimdal_oldest')] or [0])
        wc = max([r.get('wexp_crit', 0) for r in d['by']['wexp']] or [0])
        d['missing_updates'] = max(hc, wc)
        d['updates_overdue'] = bool(d['missing_updates'] and (not ho or ho < NOW - 14 * DAY))     # unknown age counts as overdue
        d['reboot'] = any(r.get('wexp_reboot') for r in d['by']['wexp']) or any(r.get('pdq_reboot') and r.get('pdq_boot', NOW) < NOW - 7 * DAY for r in d['by']['pdq'])
        n = d['by']['nessus']
        d['n_crit'] = max([r.get('n_crit', 0) for r in n] or [0]); d['n_high'] = max([r.get('n_high', 0) for r in n] or [0])
        d['n_kev'] = max([r.get('n_kev', 0) for r in n] or [0]); d['n_eol'] = max([r.get('n_eol', 0) for r in n] or [0])
        d['scanned'] = max([r['last_seen'] for r in n] or [0])
        # physical age
        ws = max([r.get('xensam_wstart', 0) for r in d['by']['xensam']] or [0])
        d['purchased'] = ws if d['physical'] else 0
        d['age'] = (NOW - ws) / DAY / 365.25 if d['physical'] and ws else None
        acts, iss = [], []
        ag = d['agents']
        if active or d['status'] == 'Stale':
            if ag.get('trend') == 'missing': acts.append(('P1', 'Install Trend Vision One agent'))
            if ag.get('heimdal') == 'missing': acts.append(('P1', 'Install Heimdal agent (patching)'))
            if d['os_supported'] == 'no': acts.append(('P1', f"Unsupported OS ({d['os_name']}) - upgrade, migrate or isolate"))
            if d['updates_overdue']: acts.append(('P1', f"Install {d['missing_updates']} critical/important update(s) - over 14 days"))
            elif d['missing_updates']: acts.append(('P2', f"Install {d['missing_updates']} critical/important update(s) within 14 days"))
            if d['n_kev']: acts.append(('P1', f"Fix {d['n_kev']} known-exploited vulnerabilit{'y' if d['n_kev'] == 1 else 'ies'} (Nessus/KEV)"))
            if ag.get('monitoring') == 'missing': acts.append(('P2', 'Add monitoring (windows_exporter or WhatsUp Gold)'))
            if ag.get('monitoring') == 'silent': acts.append(('P2', 'Monitoring reports it down / not answering'))
            for a in ('trend', 'heimdal'):
                if ag.get(a) == 'silent': acts.append(('P2', f'Repair {LABEL[a]} agent (not checking in 7d+)'))
            if d['reboot']: acts.append(('P2', 'Reboot to finish installing updates'))
            if d['os_supported'] == 'yes' and d['os_eos'] and d['os_eos'] < NOW + 180 * DAY:
                acts.append(('P2', f"Plan OS upgrade - support ends {datetime.fromtimestamp(d['os_eos'], timezone.utc):%d %b %Y}"))
            if SEC.get('nessus') and setting('NESSUS_REQUIRED', 'yes') == 'yes' and not d['platform'].startswith('Azure') and (not d['scanned'] or d['scanned'] < NOW - 30 * DAY):
                acts.append(('P3', 'Not scanned by Nessus in 30 days - add to a scan'))
            if d['age'] and d['age'] > REPLACE_YEARS: acts.append(('P3', f"Hardware {d['age']:.0f} years old - plan replacement"))
            if SEC.get('ad') and not d['in']['ad'] and not d['linux'] and not d['platform'].startswith(('ESXi', 'Azure')): iss.append('Not in AD (workgroup)')
        elif d['status'] == 'Powered off':
            acts.append(('P3', 'Powered off - decommission (remove from AD, consoles, backups) or document why kept'))
        elif d['status'] in ('Dormant', 'Not seen'):
            acts.append(('P3', 'Not seen 60d+ - confirm decommissioned and remove from AD / consoles'))
        hosts_seen = sorted({f"{LABEL[r['source']]}={r['host']}" for r in d['records'] if r['host'] and r['host'] != d['host'] and r['source'] not in ENRICH_ONLY})
        dup = [LABEL[s] for s in SOURCES if s not in ENRICH_ONLY and len({r['host_raw'].upper() for r in d['by'][s]}) > 1]
        if hosts_seen: iss.append('Named differently in ' + ', '.join(hosts_seen[:3]))
        if dup: acts.append(('P4', 'Delete duplicate record in ' + '/'.join(dup)))
        d['actions'] = acts
        d['priority'] = min([p for p, _ in acts] or [''])
        d['issues'] = iss + [a for _, a in acts]
        d['dupes'] = dup

    # ---- metrics
    OUT = []

    def esc(v): return str(v if v is not None else '').replace('\\', '\\\\').replace('"', '\\"').replace('\n', ' ').replace('\r', ' ')[:200]

    def m(name, labels, value):
        if value is None: return
        value = round(float(value), 3); value = int(value) if value.is_integer() else value
        lab = ','.join(f'{k}="{esc(v)}"' for k, v in labels.items())
        OUT.append(f'server_{name}{{{lab}}} {value}' if lab else f'server_{name} {value}')

    def ymd(t): return datetime.fromtimestamp(t, timezone.utc).strftime('%Y-%m-%d') if t else ''

    def os_state(d):
        if d['status'] != 'Active': return ''
        if d['os_supported'] == 'no': return 'Unsupported OS'
        if d['updates_overdue']: return 'Updates over 14 days'
        if d['missing_updates']: return 'Updates due (under 14 days)'
        if d['reboot']: return 'Reboot pending'
        if d['os_eos'] and d['os_eos'] < NOW + 180 * DAY: return 'Support ends within 6 months'
        if d['os_supported'] == 'unknown': return 'Unknown OS - check'
        return 'Compliant'
    MON_LABEL = dict(LABEL)
    for d in servers:
        lab = {'id': d['host'], 'hostname': d['host'], 'os': d['os'][:60], 'os_name': d['os_name'],
               'os_support': {'yes': 'Supported', 'no': 'OUT OF SUPPORT', 'unknown': 'Check'}[d['os_supported']], 'os_eos': ymd(d['os_eos']),
               'platform': d['platform'], 'hypervisor': d['hypervisor'], 'power': d['power'], 'location': d['location'], 'status': d['status'],
               'model': d['model'], 'serial': d['serial'], 'sources': ' '.join(LABEL[s] for s in SOURCES if d['in'][s]),
               'agent_trend': d['agents'].get('trend', ''), 'agent_heimdal': d['agents'].get('heimdal', ''), 'agent_monitoring': d['agents'].get('monitoring', ''),
               'agents_gap': ', '.join(f"{MON_LABEL[a]} {st}" for a, st in d['agents'].items() if st in ('missing', 'silent')),
               'missing_updates': str(d['missing_updates']), 'nessus': f"{d['n_crit']} crit / {d['n_high']} high" + (f" / {d['n_kev']} KEV" if d['n_kev'] else '') if d['in']['nessus'] else 'not scanned',
               'os_state': os_state(d), 'actions': '; '.join(a for _, a in d['actions']), 'priority': d['priority'], 'issues': '; '.join(d['issues']),
               'purchased': ymd(d['purchased']), **{s: ('yes' if d['in'][s] else 'no') for s in SOURCES}}
        m('device_last_seen_timestamp', lab, d['last_seen'] or 0)
        if d['age'] is not None: m('device_age_years', lab, d['age'])
    act = [d for d in servers if d['status'] == 'Active']
    for st in ('Active', 'Stale', 'Dormant', 'Powered off', 'Not seen'): m('devices', {'status': st}, sum(1 for d in servers if d['status'] == st))
    for s in SOURCES:
        m('source_records', {'source': LABEL[s]}, RAW.get(s, 0))
        m('source_servers_active', {'source': LABEL[s]}, sum(1 for d in act if d['in'][s]))
        m('source_missing_active', {'source': LABEL[s]}, sum(1 for d in act if not d['in'][s]))
        m('section_ok', {'section': s}, SEC.get(s, 0))
    for a in REQUIRED:
        for st in ('ok', 'silent', 'missing', 'unknown', 'n/a'):
            m('required_agent', {'agent': LABEL[a], 'state': st}, sum(1 for d in act if d['agents'].get(a) == st))
    m('required_all_ok', {}, sum(1 for d in act if all(d['agents'].get(a) in ('ok', 'n/a') for a in REQUIRED)))
    combos = {}
    for d in act:
        miss = [LABEL[a] for a in REQUIRED if d['agents'].get(a) == 'missing']; quiet = [LABEL[a] for a in REQUIRED if d['agents'].get(a) == 'silent']
        k = 'All agents OK' if not miss and not quiet else ' + '.join(([f"No {'/'.join(miss)}"] if miss else []) + ([f"{'/'.join(quiet)} silent/down"] if quiet else []))
        combos[k] = combos.get(k, 0) + 1
    for k, v in combos.items(): m('agent_combo', {'combo': k}, v)
    for a in REQUIRED:
        for b in REQUIRED:
            if a != b: m('agent_variance', {'has': LABEL[a], 'lacks': LABEL[b]}, sum(1 for d in act if d['agents'].get(a) in ('ok', 'silent') and d['agents'].get(b) == 'missing'))

    def count(rows, key, name, lab):
        c = {}
        for d in rows:
            for k in (key(d) if isinstance(key(d), list) else [key(d)]): c[k] = c.get(k, 0) + 1
        for k, v in sorted(c.items(), key=lambda x: -x[1])[:60]: m(name, {lab: k or '(none)'}, v)
    count(act, os_state, 'os_compliance', 'state')
    count(act, lambda d: f"{d['os_name']} - {d['os_supported']}", 'by_os', 'os')
    count(act, lambda d: d['platform'], 'by_platform', 'platform')
    count(act, lambda d: d['location'], 'by_location', 'location')
    count(servers, lambda d: d['status'], 'by_status', 'status')
    acts_c = {}
    for d in servers:
        for p, a in d['actions']:
            k = re.sub(r' - support ends .*$', '', a)
            k = re.sub(r'^(Install|Fix) \d+ ', r'\1 ', k).replace('update(s)', 'updates').replace('vulnerabilities', 'vulnerability')
            k = re.sub(r'^Hardware \d+ years old', f'Hardware over {REPLACE_YEARS:g} years old', k)
            k = (p, re.sub(r'^(Delete duplicate record) in .*$', r'\1', k))
            acts_c[k] = acts_c.get(k, 0) + 1
    for (p, a), v in acts_c.items(): m('helpdesk_action', {'priority': p, 'action': a}, v)
    for p in ('P1', 'P2', 'P3', 'P4'): m('by_priority', {'priority': p}, sum(1 for d in servers if d['priority'] == p))
    m('aligned', {}, sum(1 for d in act if not any(p in ('P1', 'P2') for p, _ in d['actions'])))
    m('missing_updates_total', {}, sum(d['missing_updates'] for d in act))
    up = 1 if sum(SEC.values()) >= 2 else 0
    m('up', {}, up); m('collector_last_run_timestamp', {}, int(time.time()))

    if CSVOUT:
        cols = ['hostname', 'status', 'platform', 'hypervisor', 'power', 'location', 'os', 'os_name', 'os_support', 'os_eos', 'trend', 'heimdal', 'monitoring',
                'missing_updates', 'nessus', 'priority', 'actions', 'sources', 'last_seen', 'model', 'serial', 'purchased']
        with open(CSVOUT, 'w', newline='', encoding='utf-8-sig') as f:
            w = csv.writer(f); w.writerow(cols)
            for d in sorted(servers, key=lambda d: (d['priority'] or 'P9', d['host'])):
                w.writerow([d['host'], d['status'], d['platform'], d['hypervisor'], d['power'], d['location'], d['os'], d['os_name'], d['os_supported'], ymd(d['os_eos']),
                            d['agents'].get('trend', ''), d['agents'].get('heimdal', ''), d['agents'].get('monitoring', ''), d['missing_updates'],
                            f"{d['n_crit']}/{d['n_high']}/{d['n_kev']}", d['priority'], '; '.join(a for _, a in d['actions']),
                            ' '.join(LABEL[s] for s in SOURCES if d['in'][s]), ymd(d['last_seen']), d['model'], d['serial'], ymd(d['purchased'])])
        log('wrote', CSVOUT, len(servers), 'rows')
    seen_k, body = set(), []
    for line in OUT:
        k = line.rsplit(' ', 1)[0]
        if k not in seen_k: seen_k.add(k); body.append(line)
    summary = f"{len(servers)} servers ({len(act)} active) from {len(records)} records; sections {SEC}"
    if DEBUG:
        print('\n'.join(l for l in body if not l.startswith('server_device_')))
        print('\n'.join([l for l in body if l.startswith('server_device_last_seen')][:4]))
        log(len(body), 'series;', summary); return
    st, r = http(f'{PG}/metrics/job/servers', data=('\n'.join(body) + '\n').encode(), method='PUT' if up else 'POST', headers={'Content-Type': 'text/plain'}, retries=2)
    if st in (200, 202): log('pushed', len(body), 'series;', summary)
    else: log('ERROR push failed:', st, str(r)[:300]); sys.exit(1)


if __name__ == '__main__':
    main()

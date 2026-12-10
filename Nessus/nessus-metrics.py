#!/usr/bin/env python3
"""
Nessus Professional -> Prometheus Pushgateway (job="nessus"). Read-only.

For the latest completed run of each scan (all scans, or the ones named in NESSUS_SCANS) it exports the .nessus
results and pushes, per host:
  - finding counts by severity,
  - end-of-life software findings (Nessus "unsupported by vendor" / SEoL plugins),
  - known-exploited findings: any CVE on the CISA KEV list (and Nessus's own "exploited by malware" flag),
  - one row per EOL or known-exploited finding (for the tables), with KEV ransomware use flagged.
A host scanned by several scans uses its most recent scan.

Env (from Secret cabi-collector-creds, nessus.env):
  NESSUS_URL=https://tenable-nessus.cabi.org:8834   NESSUS_ACCESS_KEY=...   NESSUS_SECRET_KEY=...
  NESSUS_SCANS="Scan A,Scan B"   (optional - default: every scan)
  NESSUS_CA=/path/ca.pem         (optional - default: don't verify the self-signed certificate)
  PUSHGATEWAY_URL                (default http://pushgateway.monitoring.svc:9091)
  KEV_URL                        (default CISA's JSON feed)
Usage: nessus-metrics.py [--dry-run] [--file scan.nessus ...]   (--file = parse local exports, for testing)
"""
import json, os, re, ssl, sys, time, urllib.request, xml.etree.ElementTree as ET

PG = os.environ.get('PUSHGATEWAY_URL', 'http://pushgateway.monitoring.svc:9091').rstrip('/')
KEV_URL = os.environ.get('KEV_URL', 'https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json')
SEV = {0: 'info', 1: 'low', 2: 'medium', 3: 'high', 4: 'critical'}
EOL_NAME = re.compile(r'\b(unsupported|SEoL|end of life|end-of-life|no longer supported|EOL)\b', re.I)
args = sys.argv[1:]
DRY = '--dry-run' in args
FILES = [a for i, a in enumerate(args) if i > 0 and args[i - 1] == '--file']

def log(*a): print(time.strftime('%Y-%m-%dT%H:%M:%S'), *a, file=sys.stderr, flush=True)

def ctx():
    ca = os.environ.get('NESSUS_CA')
    if ca: return ssl.create_default_context(cafile=ca)
    c = ssl.create_default_context(); c.check_hostname = False; c.verify_mode = ssl.CERT_NONE   # self-signed Nessus cert
    return c

def nessus(path, method='GET', body=None, raw=False):
    url = os.environ['NESSUS_URL'].rstrip('/') + path
    req = urllib.request.Request(url, method=method, data=json.dumps(body).encode() if body is not None else None,
        headers={'X-ApiKeys': f"accessKey={os.environ['NESSUS_ACCESS_KEY']}; secretKey={os.environ['NESSUS_SECRET_KEY']}",
                 'Content-Type': 'application/json', 'Accept': 'application/json'})
    with urllib.request.urlopen(req, timeout=120, context=ctx()) as r:
        data = r.read()
    return data if raw else json.loads(data or b'{}')

def export(scan_id):
    f = nessus(f'/scans/{scan_id}/export', 'POST', {'format': 'nessus'})['file']
    for _ in range(120):                         # up to ~10 minutes for big scans
        if nessus(f'/scans/{scan_id}/export/{f}/status').get('status') == 'ready': break
        time.sleep(5)
    else: raise RuntimeError(f'export of scan {scan_id} not ready after 10 minutes')
    return nessus(f'/scans/{scan_id}/export/{f}/download', raw=True)

def load_kev():
    try:
        with urllib.request.urlopen(KEV_URL, timeout=60) as r:
            d = json.load(r)
        return {v['cveID']: v for v in d.get('vulnerabilities', [])}, 1
    except Exception as e:
        log('WARNING: CISA KEV list not downloaded -', e, '- using Nessus attributes only'); return {}, 0

def esc(s): return str(s).replace('\\', '').replace('"', "'").replace('\n', ' ')[:180]

def parse(xml_bytes, scan_name, kev, hosts):
    root = ET.fromstring(xml_bytes)
    for rh in root.iter('ReportHost'):
        props = {t.get('name'): (t.text or '') for t in rh.iter('tag')}
        name = (props.get('host-fqdn') or props.get('hostname') or props.get('netbios-name') or rh.get('name') or '').lower()
        name = name.split('.')[0] if not re.match(r'^\d+(\.\d+){3}$', name) else name     # short name, like the other dashboards
        end = props.get('HOST_END_TIMESTAMP') or ''
        try: end = int(end)
        except ValueError:
            try: end = int(time.mktime(time.strptime(props.get('HOST_END', ''), '%a %b %d %H:%M:%S %Y')))
            except ValueError: end = 0
        if name in hosts and hosts[name]['end'] >= end: continue                         # keep the newest scan per host
        h = {'end': end, 'scan': scan_name, 'ip': props.get('host-ip', rh.get('name')), 'os': props.get('operating-system', '').split('\n')[0],
             'cred': 'yes' if props.get('Credentialed_Scan', '').lower() == 'true' else 'no', 'sev': {s: 0 for s in SEV.values()}, 'rows': []}
        for it in rh.iter('ReportItem'):
            sev = int(it.get('severity', '0')); h['sev'][SEV.get(sev, 'info')] += 1
            g = lambda tag: (it.findtext(tag) or '').strip()
            cves = sorted({c.text.strip() for c in it.findall('cve') if c.text})
            kev_hits = [c for c in cves if c in kev]
            is_kev = bool(kev_hits) or bool(g('cisa-known-exploited'))
            ransom = any(kev[c].get('knownRansomwareCampaignUse', '').lower() == 'known' for c in kev_hits)
            is_eol = g('unsupported_by_vendor').lower() == 'true' or bool(EOL_NAME.search(it.get('pluginName', '')))
            malware = g('exploited_by_malware').lower() == 'true'
            if not (is_kev or is_eol): continue
            h['rows'].append({'plugin_id': it.get('pluginID'), 'plugin': it.get('pluginName', ''), 'family': it.get('pluginFamily', ''),
                              'severity': SEV.get(sev, 'info'), 'kev': int(is_kev), 'ransomware': int(ransom), 'eol': int(is_eol),
                              'malware': int(malware), 'cves': ','.join((kev_hits or cves)[:5]) + (' +' if len(kev_hits or cves) > 5 else ''),
                              'kev_added': min((kev[c].get('dateAdded', '') for c in kev_hits), default='')})
        hosts[name] = h

def main():
    t0 = time.time(); kev, kev_ok = load_kev(); hosts = {}; scans = []; up = 1
    try:
        if FILES:
            for f in FILES: parse(open(f, 'rb').read(), os.path.basename(f), kev, hosts); scans.append((os.path.basename(f), int(time.time()), 0))
        else:
            wanted = {s.strip().strip('"\'').strip().lower() for s in os.environ.get('NESSUS_SCANS', '').strip('"\'').split(',') if s.strip().strip('"\'')}
            visible = nessus('/scans').get('scans') or []
            log(f'{len(visible)} scan(s) visible to these API keys: ' + ', '.join(f"{s['name']} ({s.get('status')})" for s in visible))
            if wanted:
                missing = wanted - {s['name'].strip().lower() for s in visible}
                if missing: log('WARNING: NESSUS_SCANS names not found:', ', '.join(sorted(missing)))
            for s in visible:
                if wanted and s['name'].strip().lower() not in wanted: continue
                if s.get('status') not in ('completed', 'imported') and not s.get('last_modification_date'):
                    log('skipping', s['name'], '- no completed run yet'); continue
                try:
                    before = len(hosts); parse(export(s['id']), s['name'], kev, hosts)
                    scans.append((s['name'], int(s.get('last_modification_date') or 0), len(hosts) - before)); log('scan', s['name'], 'ok')
                except Exception as e:
                    log('WARNING: scan', s['name'], 'skipped -', e)
    except Exception as e:
        log('ERROR:', e); up = 0

    out = ['# TYPE nessus_up gauge', f'nessus_up {up}', f'nessus_kev_list_ok {kev_ok}', f'nessus_kev_list_entries {len(kev)}']
    for n, ts, nh in scans:
        out += [f'nessus_scan_last_run_timestamp{{scan="{esc(n)}"}} {ts}']
    for host, h in sorted(hosts.items()):
        L = f'host="{esc(host)}"'
        out.append(f'nessus_host_info{{{L},ip="{esc(h["ip"])}",os="{esc(h["os"])}",credentialed="{h["cred"]}",scan="{esc(h["scan"])}"}} 1')
        out.append(f'nessus_host_last_scan_timestamp{{{L}}} {h["end"]}')
        for s, c in h['sev'].items(): out.append(f'nessus_host_findings{{{L},severity="{s}"}} {c}')
        out.append(f'nessus_host_kev_findings{{{L}}} {sum(r["kev"] for r in h["rows"])}')
        out.append(f'nessus_host_eol_findings{{{L}}} {sum(r["eol"] for r in h["rows"])}')
        for r in h['rows']:
            out.append('nessus_finding{%s,plugin_id="%s",plugin="%s",family="%s",severity="%s",kev="%d",ransomware="%d",eol="%d",malware="%d",cves="%s",kev_added="%s"} 1' % (
                L, esc(r['plugin_id']), esc(r['plugin']), esc(r['family']), r['severity'], r['kev'], r['ransomware'], r['eol'], r['malware'], esc(r['cves']), esc(r['kev_added'])))
    out += [f'nessus_hosts_total {len(hosts)}', f'nessus_collector_duration_seconds {time.time() - t0:.1f}',
            f'nessus_collector_last_run_timestamp {int(time.time())}']
    body = '\n'.join(out) + '\n'
    if DRY: print(body); return
    req = urllib.request.Request(f'{PG}/metrics/job/nessus', data=body.encode(), method='PUT')   # PUT replaces the whole group
    urllib.request.urlopen(req, timeout=30).read()
    log(f'pushed {len(hosts)} hosts, {sum(len(h["rows"]) for h in hosts.values())} EOL/known-exploited findings')

if __name__ == '__main__':
    main()

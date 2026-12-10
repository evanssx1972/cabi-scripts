#!/usr/bin/env python3
"""Website certificate checker -> Pushgateway, for the Certificates tab of the NOC hub.
Reads /config/cert-targets.csv (ConfigMap cert-targets, made from the Master Products workbook by build_cert_targets.py).

   python3 cert-metrics.py              certificates (job="certs", hourly)
   python3 cert-metrics.py --domains    domain registrations via RDAP (job="certs_domains", daily)
   add --debug to print instead of pushing.  Needs outbound 443 only; no credentials.

For every host with check=yes it opens a TLS connection to host:443 (SNI = host) and reads the certificate the site
actually serves - WITHOUT trusting it first, so an expired or wrong certificate is still read - then repeats the
handshake with normal browser-style verification to see whether a browser would accept it.
Status (first that applies): DNS not found | No HTTPS | Timeout | Expired | Name mismatch | Untrusted | OK
Only the site's own (leaf) certificate is dated; a broken chain shows as Untrusted.

Metrics (job="certs"):
  cert_target_info{host,role,domain,products,owner,hosting,supported_by,ssl_supplier,ssl_process,domain_status} 1
  cert_status_info{host,role,status,issuer,subject,error} 1
  cert_expiry_timestamp{host,role}           notAfter of the served certificate (absent when none was read)
  cert_valid{host,role}                      1 = a browser would accept it now
  cert_reachable{host,role}                  1 = a certificate was read
  cert_workbook_expiry_timestamp{host}       "SSL certificate expiry date" in the workbook (to spot a stale workbook)
  cert_skipped_info{host,role,reason,products,owner} 1    rows of the workbook we deliberately do not check
  cert_checks{status}, cert_up, cert_collector_last_run_timestamp
Metrics (job="certs_domains"):
  cert_domain_expiry_timestamp{domain,registrar}   registry expiry date (RDAP)
  cert_domain_info{domain,domain_status,registrar,rdap} 1     rdap = ok | error text
  cert_domain_workbook_expiry_timestamp{domain}
  certdomains_up, certdomains_collector_last_run_timestamp"""
import csv, json, os, socket, ssl, sys, tempfile, time, urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone

CSV = os.environ.get('CERT_TARGETS', '/config/cert-targets.csv')
PG = os.environ.get('PUSHGATEWAY_URL', 'http://pushgateway.monitoring.svc:9091')
PORT = int(os.environ.get('CERT_PORT', '443'))   # only for testing
TIMEOUT = float(os.environ.get('CERT_TIMEOUT', '10'))
DEBUG, DOMAINS = '--debug' in sys.argv, '--domains' in sys.argv
OUT = []


def log(*a): print(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), *a, file=sys.stderr)
def esc(v): return str(v if v is not None else '').replace('\\', '\\\\').replace('"', '\\"').replace('\n', ' ').replace('\r', ' ')[:200]


def m(name, labels, value):
    lab = ','.join(f'{k}="{esc(v)}"' for k, v in labels.items())
    OUT.append(f'{name}{{{lab}}} {value}' if lab else f'{name} {value}')


def day(s):
    try: return int(datetime.strptime(s.strip(), '%Y-%m-%d').replace(tzinfo=timezone.utc).timestamp())
    except (ValueError, AttributeError): return None


def push(job, ok):
    data = ('\n'.join(OUT) + '\n').encode()
    if DEBUG: print(data.decode()); return
    urllib.request.urlopen(urllib.request.Request(f'{PG}/metrics/job/{job}', data=data, method='PUT' if ok else 'POST'), timeout=30)
    log('pushed', len(OUT), 'series to job', job)


def name_of(rdn):   # (( ('commonName','x'),), (('organizationName','y'),)) -> {'commonName': 'x', ...}
    return {k: v for part in rdn or () for k, v in part}


def host_matches(host, cert):
    names = [v.lower() for k, v in cert.get('subjectAltName', ()) if k == 'DNS'] or [name_of(cert.get('subject')).get('commonName', '').lower()]
    for n in names:
        if n == host or (n.startswith('*.') and host.count('.') == n.count('.') and host.endswith(n[1:])): return True
    return False


def decode(der):
    """Parse a DER certificate with the standard library only (no 'cryptography' in the alpine image)."""
    with tempfile.NamedTemporaryFile('w', suffix='.pem', delete=False) as f:
        f.write(ssl.DER_cert_to_PEM_cert(der)); p = f.name
    try: return ssl._ssl._test_decode_cert(p)
    finally: os.unlink(p)


def check(host):
    r = {'status': 'OK', 'error': '', 'cert': None, 'valid': 0}
    try:
        socket.getaddrinfo(host, PORT, proto=socket.IPPROTO_TCP)
    except socket.gaierror as x:
        r.update(status='DNS not found', error=str(x)); return r
    # 1) read whatever certificate the site serves
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    try:
        with socket.create_connection((host, PORT), timeout=TIMEOUT) as s, ctx.wrap_socket(s, server_hostname=host) as t:
            der = t.getpeercert(binary_form=True)
        r['cert'] = decode(der)
    except (socket.timeout, TimeoutError):
        r.update(status='Timeout', error=f'no answer on 443 within {TIMEOUT:.0f}s'); return r
    except (ConnectionRefusedError, ConnectionResetError, ssl.SSLError, OSError) as x:
        r.update(status='No HTTPS', error=str(x) or type(x).__name__); return r
    # 2) would a browser accept it?
    try:
        vctx = ssl.create_default_context()
        vctx.verify_flags &= ~getattr(ssl, 'VERIFY_X509_STRICT', 0)      # judge like a browser, not stricter
        with socket.create_connection((host, PORT), timeout=TIMEOUT) as s, vctx.wrap_socket(s, server_hostname=host):
            r['valid'] = 1
    except ssl.SSLCertVerificationError as x:
        r['error'] = x.verify_message or str(x)
    except Exception as x:
        r['error'] = str(x) or type(x).__name__
    c = r['cert']
    exp = ssl.cert_time_to_seconds(c['notAfter'])
    r['expiry'] = int(exp)
    if exp < time.time(): r.update(status='Expired', error=f"expired {c['notAfter']}")
    elif not host_matches(host, c): r['status'] = 'Name mismatch'
    elif not r['valid']: r['status'] = 'Untrusted'
    return r


def rdap(domain):
    """Registry expiry date and registrar for a domain (rdap.org sends us to the right registry)."""
    req = urllib.request.Request(f'https://rdap.org/domain/{domain}', headers={'Accept': 'application/rdap+json', 'User-Agent': 'cabi-cert-collector'})
    d = json.load(urllib.request.urlopen(req, timeout=20))
    exp = next((e.get('eventDate') for e in d.get('events', []) if e.get('eventAction') == 'expiration'), None)
    reg = ''
    for e in d.get('entities', []):
        if 'registrar' in (e.get('roles') or []):
            reg = next((v[3] for v in (e.get('vcardArray') or [None, []])[1] if v[0] == 'fn'), '') or e.get('handle', '')
    ts = int(datetime.fromisoformat(exp.replace('Z', '+00:00')).timestamp()) if exp else None
    return ts, reg


rows, up = [], 0
try:
    with open(CSV, newline='', encoding='utf-8-sig') as f:
        rows = [{k.strip(): (v or '').strip() for k, v in r.items() if k} for r in csv.DictReader(f)]
    up = 1
except Exception as x:
    log('ERROR reading', CSV, x)
todo = [r for r in rows if r.get('check', '').lower() == 'yes' and r.get('host')]

if DOMAINS:
    doms = {}
    for r in todo: doms.setdefault(r['domain'] or r['host'], r)
    def one(d):
        try: return d, *rdap(d), 'ok'
        except Exception as x: return d, None, '', str(x)[:120]
    with ThreadPoolExecutor(4) as ex:      # gentle on the registries
        for d, ts, reg, state in ex.map(one, sorted(doms)):
            r = doms[d]
            m('cert_domain_info', {'domain': d, 'domain_status': r.get('domain_status', ''), 'registrar': reg, 'rdap': state}, 1)
            if ts: m('cert_domain_expiry_timestamp', {'domain': d, 'registrar': reg}, ts)
            wb = day(r.get('workbook_domain_expiry', ''))
            if wb: m('cert_domain_workbook_expiry_timestamp', {'domain': d}, wb)
            if state != 'ok': log('WARN rdap', d, state)
    m('certdomains_up', {}, up); m('certdomains_collector_last_run_timestamp', {}, int(time.time()))
    try: push('certs_domains', up)
    except Exception as x: log('ERROR push failed:', x); sys.exit(1)
    sys.exit(0)

counts = {}
for r in rows:
    if r.get('check', '').lower() != 'yes' and r.get('host'):
        m('cert_skipped_info', {'host': r['host'], 'role': r.get('role', ''), 'reason': r.get('reason', ''),
                                'products': r.get('products', ''), 'owner': r.get('owner', '')}, 1)
with ThreadPoolExecutor(16) as ex:
    results = list(ex.map(lambda r: (r, check(r['host'])), todo))
for r, x in results:
    h, role = r['host'], r.get('role', '')
    k = {'host': h, 'role': role}
    m('cert_target_info', {**k, **{c: r.get(c, '') for c in ('domain', 'products', 'owner', 'hosting', 'supported_by', 'ssl_supplier',
                                                             'ssl_process', 'domain_status')}}, 1)
    c = x['cert'] or {}
    iss = name_of(c.get('issuer'))
    m('cert_status_info', {**k, 'status': x['status'], 'issuer': iss.get('organizationName') or iss.get('commonName', ''),
                           'subject': name_of(c.get('subject')).get('commonName', ''), 'error': x['error']}, 1)
    m('cert_reachable', k, 1 if c else 0)
    m('cert_valid', k, x['valid'])
    if 'expiry' in x: m('cert_expiry_timestamp', k, x['expiry'])
    wb = day(r.get('workbook_ssl_expiry', ''))
    if wb: m('cert_workbook_expiry_timestamp', {'host': h}, wb)
    counts[x['status']] = counts.get(x['status'], 0) + 1
    if x['status'] != 'OK': log(f"{x['status']:14} {h}  {x['error']}")
for s in ('OK', 'Expired', 'Name mismatch', 'Untrusted', 'No HTTPS', 'Timeout', 'DNS not found'):
    m('cert_checks', {'status': s}, counts.get(s, 0))
m('cert_up', {}, up); m('cert_collector_last_run_timestamp', {}, int(time.time()))
log(len(todo), 'hosts checked', counts)
try: push('certs', up)
except Exception as x: log('ERROR push failed:', x); sys.exit(1)

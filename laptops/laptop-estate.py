#!/usr/bin/env python3
"""Laptop estate - one 'source of truth' built from every tool that knows about CABI endpoints. Read-only.

Sources (each optional; a source that fails is reported as laptop_section_ok{section=...}=0 and the rest still run):
  ad           Active Directory computers + users over LDAP(S)          ad.env           (needs: pip ldap3)
  pdq          PDQ Connect REST API  https://app.pdq.com/v1/api         pdq.env
  xensam       Xensam Xupervisor API (DreamFactory, needs enabling by Xensam) or a Computers export   xensam.env
  ems          FortiClient EMS  (same login as ems-metrics.sh)          ems.env
  trend        Trend Vision One endpoint inventory                      tv1.env
  intune       Intune managed devices via Microsoft Graph               mssecurity.env
  freshservice Freshservice asset register (laptop asset types)         freshservice.env
Age / replacement:
  xensam       warranty start/end (Xensam pulls it from Dell/Lenovo automatically) - ~99% of active laptops
  pdq          PDQ Connect warranty data if you add it (custom fields or PDQ_WARRANTY_CSV) - the PDQ API has none
  (optional, only for laptops PDQ has no date for; cached in $CACHE_DIR/warranty.json)
  dell         Dell TechDirect warranty API (ship date from service tag) dell.env
  lenovo       Lenovo warranty API (ship date from serial)               lenovo.env
  fallback     Freshservice acquisition date -> model year estimate -> first seen (AD created / Intune enrolled)

Records are joined into one device by normalised hostname AND by serial number (so a renamed laptop still lines up).

  python3 laptop-estate.py --discover          show what each source returns (counts + field names of the first record)
  python3 laptop-estate.py --debug             print the metrics instead of pushing
  python3 laptop-estate.py --csv estate.csv    also write the full joined table as CSV (open in Excel)
  python3 laptop-estate.py --fixtures DIR      read <source>.json from DIR instead of calling the APIs (testing)
Runs every hour as CronJob monitoring/laptop-collector -> Pushgateway job="laptops".
"""
import csv, ipaddress, json, os, re, ssl, sys, time, urllib.error, urllib.parse, urllib.request
from datetime import datetime, timezone
from zoneinfo import ZoneInfo

CRED = os.environ.get('CRED_DIR', os.environ.get('CABI_ENV_DIR', '/creds'))
CACHE = os.environ.get('CACHE_DIR', '/cache')
PG = os.environ.get('PUSHGATEWAY_URL', 'http://pushgateway.monitoring.svc:9091')
ARGS = sys.argv[1:]
DEBUG, DISCOVER = '--debug' in ARGS, '--discover' in ARGS
FIX = ARGS[ARGS.index('--fixtures') + 1] if '--fixtures' in ARGS else None
CSVOUT = ARGS[ARGS.index('--csv') + 1] if '--csv' in ARGS else None
NOW = time.time()
DAY = 86400
SOURCES = ['ad', 'pdq', 'xensam', 'ems', 'trend', 'heimdal', 'intune', 'freshservice']
LABEL = {'ad': 'AD', 'pdq': 'PDQ', 'xensam': 'Xensam', 'ems': 'FortiClient', 'trend': 'Trend', 'heimdal': 'Heimdal', 'intune': 'Intune', 'freshservice': 'Freshservice'}
AGENTS = ['pdq', 'xensam', 'ems', 'trend', 'heimdal', 'intune']          # things installed on the laptop that check in


def log(*a): print(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), *a, file=sys.stderr)


def envfile(name):
    d = {}
    try:
        for line in open(os.path.join(CRED, name), encoding='utf-8-sig'):
            line = line.strip().replace('\r', '')
            if '=' in line and not line.startswith('#'):
                k, v = line.split('=', 1)
                d[k.strip().removeprefix('export ').strip()] = v.strip().strip('"').strip("'")
    except FileNotFoundError:
        pass
    return d


SETTINGS = envfile('laptops.env')          # optional tuning - see laptops.env.example


def setting(k, default=''): return os.environ.get(k, SETTINGS.get(k, default))


ACTIVE_DAYS = int(setting('ACTIVE_DAYS', '30'))
REQUIRED = [x.strip() for x in setting('REQUIRED_AGENTS', 'trend,pdq,ems,heimdal').split(',') if x.strip()]   # every laptop must have these
DORMANT_DAYS = int(setting('DORMANT_DAYS', '90'))
REPLACE_YEARS = float(setting('REPLACE_YEARS', '5'))
WARRANTY_TERM = float(setting('WARRANTY_TERM_YEARS', '3'))     # only used when PDQ gives a warranty END date and nothing better
LAPTOP_OU_RE = setting('LAPTOP_OU_REGEX', r'(?i)OU=[^,]*(Laptop|Notebook|Mobile)')
DESKTOP_OU_RE = setting('DESKTOP_OU_REGEX', r'(?i)OU=[^,]*(Desktop|Workstation|Kiosk)')
LAPTOP_NAME_RE = setting('LAPTOP_NAME_REGEX', r'(?i)^[A-Z]{2,3}-[A-Z0-9]{5,12}-L$')        # CABI: <site>-<service tag>-L
DESKTOP_NAME_RE = setting('DESKTOP_NAME_REGEX', r'(?i)^[A-Z]{2,3}-[A-Z0-9]{5,12}-D$')       # <site>-<service tag>-D
NAME_PREFIX = {}                                                  # hostname prefix -> country/site, last-resort location
for part in setting('SITE_PREFIXES', 'HQ=UK - HQ;UK=United Kingdom;KE=Kenya;PK=Pakistan;CH=Switzerland;IN=India;MY=Malaysia;ZM=Zambia;'
                                     'GH=Ghana;CN=China;UG=Uganda;US=USA;BR=Brazil;TT=Trinidad;NL=Netherlands;ZA=South Africa').split(';'):
    if '=' in part: NAME_PREFIX[part.split('=', 1)[0].strip().upper()] = part.split('=', 1)[1].strip()
OU_GENERIC = setting('OU_GENERIC_REGEX', r'(?i)^(laptops?|notebooks?|computers?|workstations?|desktops?|devices?|clients?|machines?|disabled|staging|win(dows)? ?1[01]|cabi)$')
SITE_SUBNETS = []                                            # "10.10.0.0/16=Wallingford (HQ); 10.20.0.0/16=Egham"
for part in setting('SITE_SUBNETS', '').split(';'):
    if '=' in part:
        net, name = part.split('=', 1)
        try: SITE_SUBNETS.append((ipaddress.ip_network(net.strip(), strict=False), name.strip()))
        except ValueError: log('WARN bad SITE_SUBNETS entry', part)

CTX_NOVERIFY = ssl.create_default_context(); CTX_NOVERIFY.check_hostname = False; CTX_NOVERIFY.verify_mode = ssl.CERT_NONE


def http(url, data=None, headers=None, method=None, verify=True, timeout=90, retries=3):
    """Returns (status, parsed JSON or text). Retries 429/5xx with back-off."""
    h = {'Accept': 'application/json', 'User-Agent': 'cabi-laptop-estate/1.0'}
    h.update(headers or {})
    if isinstance(data, (dict, list)):
        data = json.dumps(data).encode(); h.setdefault('Content-Type', 'application/json')
    elif isinstance(data, str):
        data = data.encode()
    for attempt in range(retries):
        try:
            r = urllib.request.urlopen(urllib.request.Request(url, data=data, headers=h, method=method),
                                       context=None if verify else CTX_NOVERIFY, timeout=timeout)
            body = r.read().decode('utf-8', 'replace')
            try: return r.status, json.loads(body) if body else {}
            except json.JSONDecodeError: return r.status, body
        except urllib.error.HTTPError as x:
            body = x.read().decode('utf-8', 'replace')[:400]
            if x.code in (429, 500, 502, 503, 504) and attempt < retries - 1:
                time.sleep(int(x.headers.get('Retry-After') or 0) or 10 * (attempt + 1)); continue
            return x.code, body
        except Exception as x:
            if attempt < retries - 1: time.sleep(5); continue
            return 0, str(x)
    return 0, 'retries exhausted'


# ------------------------------------------------------------------ helpers for unknown / changing API schemas
def walk(o, depth=0):
    """yield (lower-case key, value) for every key in a nested dict/list (breadth-ish, shallow first)."""
    if depth > 4: return
    if isinstance(o, dict):
        for k, v in o.items():
            yield str(k).lower().replace('_', '').replace('-', '').replace(' ', ''), v
        for v in o.values():
            if isinstance(v, (dict, list)): yield from walk(v, depth + 1)
    elif isinstance(o, list):
        for v in o[:5]:
            if isinstance(v, (dict, list)): yield from walk(v, depth + 1)


def pick(o, *keys):
    """first non-empty scalar value for any of the keys (case/underscore-insensitive, searches nested objects)."""
    want = [k.lower().replace('_', '').replace('-', '').replace(' ', '') for k in keys]
    found = {}
    for k, v in walk(o):
        if k in want and k not in found and v not in (None, '', [], {}) and not isinstance(v, (dict, list)):
            found[k] = v
    for k in want:
        if k in found: return found[k]
    return ''


def to_ts(v, tz=None):
    """ISO string / epoch s|ms / AD FILETIME / 'YYYY-MM-DD HH:MM:SS' -> epoch seconds (0 if unknown)."""
    if v in (None, '', 0, '0'): return 0
    if isinstance(v, datetime): return v.timestamp() if v.tzinfo else v.replace(tzinfo=timezone.utc).timestamp()
    if isinstance(v, (int, float)) or (isinstance(v, str) and re.fullmatch(r'\d{9,18}', v.strip())):
        n = float(v)
        if n > 1e17: return max(0, n / 1e7 - 11644473600)       # Windows FILETIME (100ns since 1601)
        if n > 1e14: return n / 1e6
        if n > 1e11: return n / 1e3
        return n
    s = str(v).strip().replace('Z', '+00:00')
    s = re.sub(r'(\.\d{6})\d+', r'\1', s)                          # .NET 7-digit fractions
    for f in ('%Y-%m-%dT%H:%M:%S.%f%z', '%Y-%m-%dT%H:%M:%S%z', '%Y-%m-%dT%H:%M:%S.%f', '%Y-%m-%dT%H:%M:%S',
              '%Y-%m-%d %H:%M:%S', '%Y-%m-%d', '%d/%m/%Y %H:%M:%S', '%d/%m/%Y %H:%M', '%d/%m/%Y', '%Y%m%d%H%M%S.%fZ', '%Y%m%d%H%M%S.0%z'):
        try:
            d = datetime.strptime(s, f)
            if not d.tzinfo: d = d.replace(tzinfo=tz or timezone.utc)
            t = d.timestamp()
            return t if 315532800 < t < NOW + 400 * DAY else 0       # ignore 1970 / 1601 / far-future junk
        except ValueError: pass
    return 0


WIN_RELEASE = {19041: ('Windows 10 20H1', 0), 19042: ('Windows 10 20H2', 0), 19043: ('Windows 10 21H1', 0), 19044: ('Windows 10 21H2', 0),
               19045: ('Windows 10 22H2', 0), 22000: ('Windows 11 21H2', 0), 22621: ('Windows 11 22H2', 0), 22631: ('Windows 11 23H2', 0),
               26100: ('Windows 11 24H2', 1), 26200: ('Windows 11 25H2', 1), 26300: ('Windows 11 26H2', 1)}       # 1 = still serviced (Enterprise) - see MIN_WIN_BUILD
MIN_WIN_BUILD = int(setting('MIN_WIN_BUILD', '26100'))          # 24H2: Windows 11 Enterprise 23H2 servicing ended 10 Nov 2026
# End of servicing (security updates) per build, by edition family. Enterprise/Education get 36 months, Pro/Home 24 months (Windows 11).
WIN_EOS = {  # build: (enterprise/education, pro/home)
    19045: ('2025-10-14', '2025-10-14'), 19044: ('2024-06-11', '2023-06-13'), 22000: ('2024-10-08', '2023-10-10'),
    22621: ('2025-10-14', '2024-10-08'), 22631: ('2026-11-10', '2025-11-11'), 26100: ('2027-10-12', '2026-10-13'),
    26200: ('2028-10-10', '2027-10-12'), 26300: ('2029-10-09', '2028-10-10')}   # 26H2: GA late 2026, dates = standard 36/24 months (check)
for part in setting('WIN_EOS_EXTRA', '').split(';'):           # e.g. "26300=2029-10-09/2028-10-10" for a new release
    if '=' in part:
        b, d2 = part.split('='); e1, _, p1 = d2.partition('/'); WIN_EOS[int(b)] = (e1.strip(), (p1 or e1).strip())


def win_support(build, edition):
    """-> (supported 'yes'/'no'/'unknown', end-of-servicing epoch or 0)"""
    if not build: return 'unknown', 0
    ent = not re.search(r'(?i)\b(pro|home|core)\b', edition or '') or re.search(r'(?i)enterprise|education', edition or '')
    if build in WIN_EOS:
        eos = datetime.strptime(WIN_EOS[build][0 if ent else 1], '%Y-%m-%d').replace(tzinfo=timezone.utc).timestamp()
        return ('yes' if eos > NOW else 'no'), eos
    if build < 19045: return 'no', 0
    if build > max(WIN_EOS): return 'unknown', 0                   # newer than anything we know - check and add with WIN_EOS_EXTRA
    return 'unknown', 0


def os_build(v):
    """'10.0.26200.9974' / '10.0 (22621)' / '... (build 26200)' / '10.0 (Build 17763)' -> 26200"""
    m_ = re.search(r'(?:10\.0\.|\(\s*(?:build\s*)?)(\d{5})', str(v or ''), re.I)
    return int(m_.group(1)) if m_ else 0


def os_release(build):
    if not build: return ''
    if build in WIN_RELEASE: return WIN_RELEASE[build][0]
    return f'Windows {"11" if build >= 22000 else "10"} (build {build})'


def os_ubr(v):
    """'10.0.26200.9974' -> 9974 (update build revision = monthly cumulative update level)"""
    m_ = re.match(r'^\s*10\.0\.\d{5}\.(\d+)', str(v or ''))
    return int(m_.group(1)) if m_ else 0


JUNK_SERIAL = re.compile(r'(?i)^(|0+|1234567890?|none|null|n/?a|unknown|default( string)?|to be filled.*|system serial number|'
                         r'chassis serial number|not specified|not applicable|oem|o\.e\.m\.?|\.+|-+|x+|123456789|serial ?number|vmware.*|parallels.*)$')


def norm_serial(s):
    s = re.sub(r'\s+', '', str(s or '')).upper()
    return '' if JUNK_SERIAL.match(s) or len(s) < 5 else s


def norm_host(h):
    h = str(h or '').strip().upper()
    h = h.split('\\')[-1].rstrip('$')
    h = h.split('.')[0]                                            # drop domain suffix
    return h if re.fullmatch(r'[A-Z0-9][A-Z0-9_-]{1,63}', h) else ''


def norm_user(u):
    u = str(u or '').strip().lower()
    if not u or u in ('(none)', 'none', 'unknown', 'system', 'n/a'): return ''
    u = u.split('\\')[-1]
    return u.split('@')[0] if '@' in u else u


def rec(source, host='', serial='', model='', manufacturer='', chassis='', os='', user='', last_seen=0, first_seen=0,
        ip='', ou='', location='', extra=None):
    r = {'source': source, 'host_raw': str(host or ''), 'host': norm_host(host), 'serial_raw': str(serial or ''),
         'serial': norm_serial(serial), 'model': str(model or '').strip(), 'manufacturer': str(manufacturer or '').strip(),
         'chassis': str(chassis or '').strip(), 'os': str(os or '').strip(), 'user': norm_user(user), 'user_raw': str(user or ''),
         'last_seen': last_seen, 'first_seen': first_seen, 'ip': str(ip or ''), 'ou': ou, 'location': location}
    r.update(extra or {})
    return r


def fixture(name):
    p = os.path.join(FIX, name + '.json')
    if not os.path.exists(p): raise FileNotFoundError(f'no fixture {p}')
    return json.load(open(p, encoding='utf-8'))


DISC = {}


def discover(src, items, note=''):
    if DISCOVER:
        first = items[0] if items else {}
        DISC[src] = f'{len(items)} records{note}; first record keys: {sorted(first.keys()) if isinstance(first, dict) else type(first).__name__}'
        if items: DISC[src] += '\n      sample: ' + json.dumps(first, default=str)[:900]


# ------------------------------------------------------------------ Active Directory
AD_USERS = {}       # sam/upn-local/mail-local -> user attrs


def load_ad():
    e = envfile('ad.env')
    uac_disabled = lambda v: bool(int(v or 0) & 2)
    if FIX:
        f = fixture('ad'); comps, users = f.get('computers', []), f.get('users', [])
    else:
        if not e.get('AD_SERVER'): raise RuntimeError('ad.env not set up (AD_SERVER, AD_USER, AD_PASSWORD, AD_BASE_DN)')
        import ldap3
        tls = None
        if e['AD_SERVER'].lower().startswith('ldaps') and e.get('AD_VERIFY', 'no').lower() not in ('yes', 'true', '1'):
            tls = ldap3.Tls(validate=ssl.CERT_NONE)
        srv = ldap3.Server(e['AD_SERVER'], get_info=ldap3.NONE, tls=tls, connect_timeout=20)
        conn = ldap3.Connection(srv, e['AD_USER'], e['AD_PASSWORD'], auto_bind=True, read_only=True, receive_timeout=120)
        base = e['AD_BASE_DN']

        def search(flt, attrs):
            out = []
            for entry in conn.extend.standard.paged_search(base, flt, attributes=attrs, paged_size=500, generator=True):
                if entry.get('type') == 'searchResEntry':
                    a = {k: (v[0] if isinstance(v, list) and len(v) == 1 else (v if v != [] else '')) for k, v in entry['attributes'].items()}
                    a['distinguishedName'] = entry['dn']; out.append(a)
            return out
        comps = search(e.get('AD_COMPUTER_FILTER', '(&(objectCategory=computer)(!(operatingSystem=*Server*)))'),
                       ['name', 'dNSHostName', 'operatingSystem', 'operatingSystemVersion', 'lastLogonTimestamp', 'whenCreated',
                        'userAccountControl', 'description', 'managedBy', 'location', 'serialNumber'])
        users = search(e.get('AD_USER_FILTER', '(&(objectCategory=person)(objectClass=user))'),
                       ['sAMAccountName', 'userPrincipalName', 'mail', 'displayName', 'physicalDeliveryOfficeName', 'department',
                        'l', 'co', 'title', 'userAccountControl'])
        conn.unbind()
    for u in users:
        info = {'sam': str(u.get('sAMAccountName') or '').lower(), 'name': str(u.get('displayName') or ''),
                'office': str(u.get('physicalDeliveryOfficeName') or ''), 'city': str(u.get('l') or ''),
                'country': str(u.get('co') or ''), 'department': str(u.get('department') or ''),
                'title': str(u.get('title') or ''), 'disabled': uac_disabled(u.get('userAccountControl')),
                'upn': str(u.get('userPrincipalName') or '').lower()}
        for k in (info['sam'], norm_user(u.get('userPrincipalName')), norm_user(u.get('mail'))):
            if k and k not in AD_USERS: AD_USERS[k] = info
    discover('ad', comps, f' computers, {len(users)} users')
    out = []
    for c in comps:
        dn = str(c.get('distinguishedName') or '')
        ou = ','.join(p for p in dn.split(',')[1:] if p.upper().startswith('OU='))
        mb = re.match(r'(?i)CN=([^,]+)', str(c.get('managedBy') or ''))
        out.append(rec('ad', host=c.get('name') or c.get('dNSHostName'), os=c.get('operatingSystem'),
                       serial=c.get('serialNumber') if not isinstance(c.get('serialNumber'), list) else '',
                       last_seen=to_ts(c.get('lastLogonTimestamp')), first_seen=to_ts(c.get('whenCreated')), ou=ou,
                       location=str(c.get('location') or '') or desc_site(c.get('description')), user='',
                       extra={'ad_osver': str(c.get('operatingSystemVersion') or ''), 'ad_disabled': uac_disabled(c.get('userAccountControl')), 'ad_description': str(c.get('description') or ''),
                              'ad_managed_by': mb.group(1) if mb else ''}))
    return out, len(comps)


# ------------------------------------------------------------------ PDQ Connect
def load_pdq():
    e = envfile('pdq.env')
    load_pdq_warranty_csv()
    if FIX: items = fixture('pdq')
    else:
        if not e.get('PDQ_API_KEY'): raise RuntimeError('pdq.env not set up (PDQ_API_KEY)')
        base = e.get('PDQ_URL', 'https://app.pdq.com/v1/api').rstrip('/')
        inc = e.get('PDQ_INCLUDES', '&includes=activeDirectory,networking')   # sections the API accepts (checked with Test-PdqConnect.ps1)
        items, page = [], 1
        while page < 200:
            st, r = http(f'{base}/devices?page={page}&pageSize=100{inc}', headers={'Authorization': f"Bearer {e['PDQ_API_KEY']}"})
            if st != 200: raise RuntimeError(f'PDQ /devices page {page} HTTP {st} {str(r)[:200]}')
            data = r.get('data', r) if isinstance(r, dict) else r
            items += data if isinstance(data, list) else []
            meta = r.get('meta', {}) if isinstance(r, dict) else {}
            if page >= int(meta.get('totalPages') or 1) or not data: break
            page += 1
            time.sleep(0.5)                            # 300 requests / 2 min limit
    discover('pdq', items)
    return [rec('pdq', host=pick(d, 'hostname', 'name', 'computerName'), serial=pick(d, 'serialNumber', 'serial', 'biosSerialNumber'),
                model=pick(d, 'model', 'systemModel'), manufacturer=pick(d, 'manufacturer', 'systemManufacturer'),
                chassis=pick(d, 'chassisType', 'chassis', 'formFactor', 'pcSystemType'),
                os=pick(d, 'osName', 'operatingSystem', 'os', 'osVersion'),
                user=pick(d, 'lastUser', 'currentUser', 'lastLoggedOnUser', 'lastLoggedInUser', 'loggedOnUser', 'primaryUser'),
                last_seen=to_ts(pick(d, 'lastOnlineAt', 'lastOnline', 'lastSeen', 'lastSeenAt', 'lastCheckIn', 'lastCheckInAt', 'onlineAt', 'updatedAt')),
                first_seen=0,                      # insertedAt = when the PDQ agent went on, not the laptop's age
                ip=pdq_ip(d), ou=pdq_ou(d), location=desc_site((d.get('activeDirectory') or {}).get('description')),
                extra={**pdq_warranty(d), 'pdq_build': os_build(d.get('osVersion')), 'pdq_ubr': os_ubr(d.get('osVersion')), 'pdq_osname': str(d.get('osFullName') or ''),
                       'pdq_reboot': str(d.get('requireReboot')).lower() == 'true', 'pdq_boot': to_ts(d.get('lastBootUpTime')), 'pdq_ad_desc': str((d.get('activeDirectory') or {}).get('description') or ''),
                       'pdq_family': str(d.get('family') or '')}) for d in items], len(items)


def pdq_ip(d):
    """first private IPv4 from PDQ's networking section (skips 169.254 / virtual adapters); falls back to the public IP."""
    for n in d.get('networking') or []:
        ip = str((n or {}).get('ipv4Address') or '')
        if re.match(r'^(10\.|172\.(1[6-9]|2\d|3[01])\.|192\.168\.)', ip): return ip
    return str(d.get('publicIpAddress') or '')


def pdq_ou(d):
    dn = str((d.get('activeDirectory') or {}).get('distinguishedName') or '')
    return ','.join(p for p in dn.split(',')[1:] if p.upper().startswith('OU='))


def desc_site(desc):
    """AD computer description 'Ruth Douglas, Wallingford' -> 'Wallingford'."""
    desc = str(desc or '').strip()
    if ',' not in desc: return ''
    site = desc.rsplit(',', 1)[1].strip()
    return site if 2 <= len(site) <= 40 and not re.search(r'\d{3,}', site) else ''


PDQ_WCSV = {}


def pdq_warranty(d):
    """Warranty / ship dates PDQ Connect holds for the device (API fields, custom fields, or a warranty CSV export)."""
    w = {'pdq_ship': to_ts(pick(d, 'shipDate', 'shippedDate', 'warrantyShipDate', 'manufactureDate', 'manufacturedDate', 'purchaseDate')),
         'pdq_wstart': to_ts(pick(d, 'warrantyStartDate', 'warrantyStart', 'warrantyStartsAt', 'coverageStartDate')),
         'pdq_wend': to_ts(pick(d, 'warrantyEndDate', 'warrantyEnd', 'warrantyEndsAt', 'warrantyExpiration', 'warrantyExpirationDate',
                                'warrantyExpiry', 'coverageEndDate'))}
    for cf in d.get('customFields') or d.get('custom_fields') or []:          # custom fields named like 'Warranty end' / 'Ship date'
        if not isinstance(cf, dict): continue
        name, val = str(cf.get('name') or cf.get('fieldName') or '').lower(), cf.get('value')
        if re.search(r'ship|manufactur|purchase', name) and not w['pdq_ship']: w['pdq_ship'] = to_ts(val)
        elif re.search(r'warranty.*(start|begin)', name) and not w['pdq_wstart']: w['pdq_wstart'] = to_ts(val)
        elif re.search(r'warranty.*(end|expir)|support.*end', name) and not w['pdq_wend']: w['pdq_wend'] = to_ts(val)
    c = PDQ_WCSV.get(norm_serial(pick(d, 'serialNumber', 'serial'))) or PDQ_WCSV.get(norm_host(pick(d, 'hostname', 'name')))
    for k, v in (c or {}).items():
        if v and not w.get(k): w[k] = v
    return w


def load_pdq_warranty_csv():
    """Optional: PDQ Connect device report export with warranty columns (PDQ_WARRANTY_CSV in pdq.env)."""
    path = envfile('pdq.env').get('PDQ_WARRANTY_CSV')
    if FIX and os.path.exists(os.path.join(FIX, 'pdq-warranty.csv')): path = os.path.join(FIX, 'pdq-warranty.csv')
    if not path or not os.path.exists(path): return
    with open(path, encoding='utf-8-sig', newline='') as f:
        for row in csv.DictReader(f):
            col = lambda *pats: next((v for k, v in row.items() if k and v and any(re.search(p, k, re.I) for p in pats)), '')
            w = {'pdq_ship': to_ts(col(r'ship', r'manufactur', r'purchase')), 'pdq_wstart': to_ts(col(r'warranty.*start', r'start.*date')),
                 'pdq_wend': to_ts(col(r'warranty.*(end|expir)', r'end.*date', r'expir'))}
            for key in (norm_serial(col(r'serial', r'service ?tag')), norm_host(col(r'host', r'^name$', r'device', r'computer'))):
                if key: PDQ_WCSV[key] = w
    log(f'pdq warranty csv: {len(PDQ_WCSV)} keys')


# ------------------------------------------------------------------ Xensam
def xensam_export_candidates(e):
    """Where the Computers export may be: XENSAM_CSV as written, the same file name in CRED_DIR (the Secret mount), or the default names."""
    c = []
    if e.get('XENSAM_CSV'):
        c += [os.path.expanduser(e['XENSAM_CSV']), os.path.join(CRED, os.path.basename(e['XENSAM_CSV']))]
    c += [os.path.join(CRED, n) for n in ('xensam-computers.csv', 'xensam-computers.xlsx')]
    return list(dict.fromkeys(c))


def xensam_export_path(e):
    return next((p_ for p_ in xensam_export_candidates(e) if os.path.isfile(p_) and os.path.getsize(p_) > 0), '')


def read_table(path):
    """CSV (comma / semicolon / tab, any encoding Excel writes) or a real .xlsx (even if it was renamed .csv) -> list of dicts."""
    raw = open(path, 'rb').read()
    if raw[:2] == b'PK':                                              # xlsx is a zip - read the first sheet with the standard library
        import zipfile, xml.etree.ElementTree as ET, io
        z = zipfile.ZipFile(io.BytesIO(raw)); ns = {'a': 'http://schemas.openxmlformats.org/spreadsheetml/2006/main'}
        shared = [''.join(t.text or '' for t in si.iter('{%s}t' % ns['a'])) for si in ET.fromstring(z.read('xl/sharedStrings.xml')).findall('a:si', ns)] \
            if 'xl/sharedStrings.xml' in z.namelist() else []
        sheet = sorted(n for n in z.namelist() if n.startswith('xl/worksheets/sheet'))[0]
        rows = []
        for r in ET.fromstring(z.read(sheet)).iter('{%s}row' % ns['a']):
            vals = {}
            for c in r.findall('a:c', ns):
                col = re.match(r'[A-Z]+', c.get('r', 'A')).group(0)
                idx = 0
                for ch in col: idx = idx * 26 + ord(ch) - 64
                v = c.find('a:v', ns); isv = c.find('a:is/a:t', ns)
                txt = (isv.text if isv is not None else v.text if v is not None else '') or ''
                if c.get('t') == 's' and txt.isdigit(): txt = shared[int(txt)]
                vals[idx - 1] = txt
            rows.append([vals.get(i, '') for i in range(max(vals) + 1)] if vals else [])
        rows = [r_ for r_ in rows if any(str(x).strip() for x in r_)]
        if not rows: return []
        head = [str(h).strip() for h in rows[0]]
        return [dict(zip(head, r_ + [''] * (len(head) - len(r_)))) for r_ in rows[1:]]
    for enc in ('utf-8-sig', 'utf-16', 'cp1252'):
        try: text = raw.decode(enc); break
        except UnicodeDecodeError: continue
    try: dialect = csv.Sniffer().sniff(text[:5000], delimiters=',;\t')
    except csv.Error: dialect = csv.excel
    import io
    return [{(k or '').strip(): v for k, v in row.items()} for row in csv.DictReader(io.StringIO(text), dialect=dialect)]


XENSAM_TABLE = '/api/v2/xearch/_table/v_all_clients_custom'     # the 'Computers' list in Xupervisor (same view the web UI uses)


def load_xensam():
    """Xensam Xupervisor. The API is DreamFactory-based: POST /api/v2/user/session -> session_token, then
    /api/v2/xearch/_table/<view> with headers X-DreamFactory-API-Key + X-DreamFactory-Session-Token.
    API access must be enabled (and the caller's IP allowed) by Xensam support. Fallback: XENSAM_CSV = an export of the Computers list."""
    e = envfile('xensam.env')
    export = xensam_export_path(e)
    if FIX: items = fixture('xensam')
    elif export and (e.get('XENSAM_CSV') or not e.get('XENSAM_URL')):
        items = read_table(export); log(f'xensam: read {len(items)} rows from export {export}')
    else:
        if not e.get('XENSAM_URL'):
            raise RuntimeError('xensam.env not set up (XENSAM_URL ...) and no Computers export found - looked for '
                               + ', '.join(xensam_export_candidates(e)))
        base = e['XENSAM_URL'].rstrip('/')               # https://cabiapi.xupervisor.com:444
        key = e.get('XENSAM_API_KEY', '')
        h = {'X-DreamFactory-API-Key': key, 'x-api-key': key}
        st, r = http(base + e.get('XENSAM_SESSION_PATH', '/api/v2/user/session'), method='POST', headers=h,
                     data={'email': e.get('XENSAM_USER', ''), 'password': e.get('XENSAM_PASSWORD', '')}, retries=1)
        if st not in (200, 201): raise RuntimeError(f'Xensam session HTTP {st} {str(r)[:200]} (API access enabled by Xensam support? IP allowed?)')
        tok = pick(r, 'session_token', 'sessionToken', 'token', 'session_id') if isinstance(r, dict) else str(r).strip('"')
        h.update({'X-DreamFactory-Session-Token': tok, 'Authorization': f'Bearer {tok}'})
        path = e.get('XENSAM_DEVICES_PATH', XENSAM_TABLE)
        flt = '' if e.get('XENSAM_INCLUDE_ARCHIVED', 'no').lower() in ('yes', 'true', '1') else '&filter=' + urllib.parse.quote("(status != 'Archived')")
        items, off, size = [], 0, int(e.get('XENSAM_PAGE_SIZE', '500'))
        while off < 50000:
            st, r = http(f'{base}{path}?limit={size}&offset={off}{flt}', headers=h)
            if st != 200: raise RuntimeError(f'Xensam {path} offset {off} HTTP {st} {str(r)[:200]}')
            data = r.get('resource', []) if isinstance(r, dict) else r
            items += data; off += len(data)
            if len(data) < size: break
        try: http(base + e.get('XENSAM_SESSION_PATH', '/api/v2/user/session'), method='DELETE', headers=h, retries=1)
        except Exception: pass
    if setting('XENSAM_INCLUDE_ARCHIVED', 'no').lower() not in ('yes', 'true', '1'):
        items = [d for d in items if str(pick(d, 'status')).lower() != 'archived']
    discover('xensam', items)

    def yes(v): return str(v).strip().lower() in ('true', '1', 'yes', 'y')

    def chassis(d):
        if yes(pick(d, 'is_portable', 'portable')): return 'laptop'
        if yes(pick(d, 'is_server', 'server')) or yes(pick(d, 'is_virtual', 'virtual')): return 'server/virtual'
        return pick(d, 'chassisType', 'chassis', 'formFactor') or ('desktop' if str(pick(d, 'is_portable')).lower() in ('false', '0', 'no') else '')

    def first_ip(v):
        ips = [x.strip() for x in str(v or '').split(';') if x.strip() and not x.strip().startswith('169.254')]
        return next((x for x in ips if re.match(r'^(10\.|172\.(1[6-9]|2\d|3[01])\.|192\.168\.)', x)), ips[0] if ips else '')
    return [rec('xensam', host=pick(d, 'computer_name', 'computerName', 'hostname', 'deviceName', 'name'),
                serial=pick(d, 'identifying_number', 'identifyingNumber', 'serialNumber', 'serial', 'serviceTag'),
                model=pick(d, 'computer_model', 'computerModel', 'model'), manufacturer=pick(d, 'manufacturer', 'vendor'),
                chassis=chassis(d), os=pick(d, 'os_name', 'osName', 'operatingSystem'),
                user=pick(d, 'last_logged_on_user', 'lastLoggedOnUser', 'lastUser'),
                last_seen=to_ts(pick(d, 'last_scanned', 'lastScanned', 'lastScanDate', 'date_updated')),
                first_seen=0,                                          # date_added = when the Xensam agent went on, not age
                ip=first_ip(pick(d, 'ip_address', 'ipAddress', 'ip')), ou=','.join(p for p in str(pick(d, 'distinguished_name')).split(',')[1:] if p.upper().startswith('OU=')),
                location=pick(d, 'org_name', 'geo_name', 'organization', 'location', 'site'),
                extra={'xensam_wstart': to_ts(pick(d, 'warranty_start_date', 'warrantyStartDate', 'warrantyStart')),
                       'xensam_wend': to_ts(pick(d, 'warranty_end_date', 'warrantyEndDate', 'warrantyEnd')),
                       'xensam_purchase': to_ts(pick(d, 'purchase_date', 'purchaseDate')),
                       'xensam_primary': norm_user(pick(d, 'primary_user_email', 'primaryUserEmail', 'primary_user', 'primaryUser')),
                       'xensam_status': str(pick(d, 'status') or ''),
                       'xensam_virtual': yes(pick(d, 'is_virtual', 'virtual')) if str(pick(d, 'is_virtual', 'virtual')) != '' else None,
                       'xensam_host': yes(pick(d, 'is_host', 'host')) if str(pick(d, 'is_host', 'host')).lower() in ('true', 'false', '1', '0') else False,
                       'xensam_hypervisor': str(pick(d, 'hypervisor_name', 'hypervisor') or '')}) for d in items], len(items)


# ------------------------------------------------------------------ FortiClient EMS
def load_ems():
    e = envfile('ems.env')
    tz = ZoneInfo(e.get('EMS_TZ', 'Europe/London'))
    if FIX: items = fixture('ems')
    else:
        if not e.get('EMS_URL'): raise RuntimeError('ems.env missing')
        import http.cookiejar
        jar = http.cookiejar.CookieJar()
        op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar), urllib.request.HTTPSHandler(context=CTX_NOVERIFY))
        url = e['EMS_URL'].rstrip('/')

        def call(method, path, body=None):
            csrf = next((c.value for c in jar if c.name == 'csrftoken'), '')
            req = urllib.request.Request(url + path, data=json.dumps(body).encode() if body is not None else None, method=method,
                                         headers={'Content-Type': 'application/json', 'Referer': url, 'X-CSRFToken': csrf})
            return json.load(op.open(req, timeout=90))
        call('POST', '/api/v1/auth/signin', {'name': e['EMS_USER'], 'password': e['EMS_PASSWORD']})
        items, off = [], 0
        try:
            while off < 20000:
                r = call('GET', f'/api/v1/endpoints/index?offset={off}&count=200')
                d = r.get('data') or {}
                page = d.get('endpoints') or d.get('items') or (d if isinstance(d, list) else [])
                items += page; off += len(page)
                if len(page) < 200: break
        finally:
            try: call('POST', '/api/v1/auth/signout')
            except Exception: pass
    items = [d for d in items if d.get('is_managed', True)]
    discover('ems', items, ' managed')

    def ems_user(d):
        users, uid = d.get('fct_users') or [], d.get('last_seen_fct_user_id')
        if not isinstance(users, list): users = [users]
        u = next((x for x in users if isinstance(x, dict) and (x.get('id') or x.get('user_id')) == uid), users[-1] if users else '')
        return pick(u, 'username', 'user_name', 'user', 'name', 'account', 'email', 'upn') if isinstance(u, dict) else u
    return [rec('ems', host=d.get('name') or d.get('host'), serial=pick(d, 'sn', 'serial_number', 'hardware_serial', 'serial'),
                model=d.get('model') or '', manufacturer=pick(d, 'manufacturer', 'vendor'), os=d.get('os_version') or '',
                user=ems_user(d), last_seen=min(to_ts(d.get('last_seen'), tz), NOW), ip=d.get('ip_addr') or '',
                extra={'ems_group': ((d.get('groups') or [{}])[0] or {}).get('group_name', '') if isinstance(d.get('groups'), list) else '',
                       'ems_ver': str(d.get('fct_version') or ''), 'ems_ver_ok': d.get('client_version_up_to_date'),
                       'ems_sig_ok': d.get('client_av_sig_version_up_to_date'), 'ems_av_on': d.get('av_enabled'), 'ems_build': os_build(d.get('os_version'))})
            for d in items], len(items)


# ------------------------------------------------------------------ Trend Vision One
def load_trend():
    e = envfile('tv1.env')
    if FIX: items = fixture('trend')
    else:
        if not e.get('TV1_API_KEY'): raise RuntimeError('tv1.env missing')
        url = e.get('TV1_URL', 'https://api.eu.xdr.trendmicro.com').rstrip('/') + '/v3.0/endpointSecurity/endpoints?top=1000'
        items, n = [], 0
        while url and n < 30:
            st, r = http(url, headers={'Authorization': f"Bearer {e['TV1_API_KEY']}"})
            if st != 200: raise RuntimeError(f'Trend endpoints HTTP {st} {str(r)[:200]}')
            items += r.get('items', []); url = r.get('nextLink'); n += 1
    discover('trend', items)
    return [rec('trend', host=pick(d, 'endpointName', 'name'), serial=pick(d, 'serialNumber', 'serial'),
                model=pick(d, 'model', 'hardwareModel'), manufacturer=pick(d, 'manufacturer'),
                os=pick(d, 'osName', 'osPlatform'), user=pick(d, 'lastLoggedOnUserAccount', 'lastLoggedOnUser', 'userAccount', 'loginAccount'),
                last_seen=max(to_ts((d.get('eppAgent') or {}).get('lastConnectedDateTime')), to_ts((d.get('edrSensor') or {}).get('lastConnectedDateTime')),
                              to_ts(d.get('lastConnectedDateTime'))),
                ip=pick(d, 'lastUsedIp', 'ipAddress', 'ipAddresses'),
                extra={'trend_type': str(d.get('type') or ''), 'trend_ver_status': str(d.get('agentVersionStatus') or ''),
                       'trend_ver': str(d.get('agentVersion') or ''), 'trend_build': os_build(d.get('osVersion'))}) for d in items], len(items)


# ------------------------------------------------------------------ Heimdal (patching agent)
def load_heimdal():
    e = envfile('heimdal.env')
    if FIX: items = fixture('heimdal')
    else:
        if not e.get('HEIMDAL_API_KEY'): raise RuntimeError('heimdal.env missing (HEIMDAL_API_KEY, HEIMDAL_CUSTOMER_ID)')
        base = e.get('HEIMDAL_URL', 'https://dashboard.heimdalsecurity.com/api/heimdalapi/2.0').rstrip('/')
        items, page = [], 1
        while page < 50:
            st, r = http(f"{base}/activeclients?customerId={e['HEIMDAL_CUSTOMER_ID']}&pageNumber={page}&pageSize=1000",
                         headers={'Authorization': f"Bearer {e['HEIMDAL_API_KEY']}"}, timeout=120)
            if st != 200: raise RuntimeError(f'Heimdal activeclients HTTP {st} {str(r)[:200]}' + (" (is this cluster's public IP trusted in Heimdal?)" if st in (401, 403) else ''))
            data = r if isinstance(r, list) else next((r[k] for k in ('data', 'items', 'results', 'value', 'activeClients') if isinstance(r, dict) and isinstance(r.get(k), list)), [])
            items += data
            if len(data) < 1000: break
            page += 1; time.sleep(7)                                   # Heimdal: 10 requests / minute
    discover('heimdal', items)

    def serial(d):                                                     # motherboardSerialSecondary = Dell service tag / Lenovo serial
        s_ = pick(d, 'motherboardSerialSecondary')
        if not s_:
            parts = [x for x in str(d.get('motherboardSerial') or '').split('/') if x]
            s_ = parts[0] if parts else ''
        return '' if re.search(r'(?i)default|o\.?e\.?m|to be filled|none|^0+$', str(s_)) else s_
    return [rec('heimdal', host=pick(d, 'hostname', 'hostName', 'computerName'), serial=serial(d), os=pick(d, 'operatingSystem', 'os'),
                user=pick(d, 'username', 'userName'), last_seen=min(to_ts(pick(d, 'lastSeen', 'lastSeenDate')), NOW), ip=pick(d, 'ipAddress'),
                extra={'heimdal_policy': str(d.get('currentGroupPolicy') or ''), 'heimdal_ver': str(d.get('version') or ''),
                       'heimdal_status': str(d.get('status') or ''), 'heimdal_modules': str(d.get('modules') or '')}) for d in items], len(items)


# ------------------------------------------------------------------ Intune
def load_intune():
    e = envfile('mssecurity.env')
    if FIX: items = fixture('intune')
    else:
        if not e.get('MS_TENANT_ID'): raise RuntimeError('mssecurity.env missing')
        st, r = http(f"https://login.microsoftonline.com/{e['MS_TENANT_ID']}/oauth2/v2.0/token", method='POST',
                     data=urllib.parse.urlencode({'grant_type': 'client_credentials', 'client_id': e['MS_CLIENT_ID'],
                                                  'client_secret': e['MS_CLIENT_SECRET'], 'scope': 'https://graph.microsoft.com/.default'}),
                     headers={'Content-Type': 'application/x-www-form-urlencoded'})
        if st != 200: raise RuntimeError(f'Graph token HTTP {st} (client secret expired?)')
        h = {'Authorization': 'Bearer ' + r['access_token']}
        fields = 'deviceName,serialNumber,model,manufacturer,chassisType,operatingSystem,osVersion,lastSyncDateTime,enrolledDateTime,userPrincipalName,emailAddress,userDisplayName,managedDeviceOwnerType'
        items = []
        for sel in (fields, fields.replace('chassisType,', '')):            # chassisType is not selectable on every tenant/version
            url, items, bad = f'https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?$select={sel}&$top=999', [], False
            while url:
                st, r = http(url, headers=h)
                if st == 400 and 'chassisType' in sel: bad = True; break
                if st != 200: raise RuntimeError(f'Intune managedDevices HTTP {st} {str(r)[:200]}')
                items += r.get('value', []); url = r.get('@odata.nextLink')
            if not bad: break
    items = [d for d in items if str(d.get('operatingSystem', '')).lower() in ('windows', 'macos', 'linux', '')]
    discover('intune', items, ' (Windows/macOS)')
    return [rec('intune', host=d.get('deviceName'), serial=d.get('serialNumber'), model=d.get('model'), manufacturer=d.get('manufacturer'),
                chassis=d.get('chassisType') or '', os=f"{d.get('operatingSystem', '')} {d.get('osVersion', '')}".strip(),
                user=d.get('userPrincipalName') or d.get('emailAddress'), last_seen=to_ts(d.get('lastSyncDateTime')),
                first_seen=to_ts(d.get('enrolledDateTime')), extra={'intune_owner': d.get('managedDeviceOwnerType') or ''}) for d in items], len(items)


# ------------------------------------------------------------------ Freshservice asset register
def load_freshservice():
    e = envfile('freshservice.env')
    if FIX:
        f = fixture('freshservice'); assets, types, locs, people, products = f['assets'], f['asset_types'], f['locations'], f['people'], f.get('products', [])
    else:
        key = e.get('FS_API_KEY') or e.get('FRESHSERVICE_API_KEY')
        dom = e.get('FS_DOMAIN') or e.get('FRESHSERVICE_DOMAIN') or 'cabinternational.freshservice.com'
        if not key: raise RuntimeError('freshservice.env not set up (FS_API_KEY)')
        import base64
        h = {'Authorization': 'Basic ' + base64.b64encode(f'{key}:X'.encode()).decode()}

        def allpages(path, key_):
            out, page = [], 1
            while page < 300:
                sep = '&' if '?' in path else '?'
                st, r = http(f'https://{dom}/api/v2/{path}{sep}per_page=100&page={page}', headers=h)
                if st != 200: raise RuntimeError(f'Freshservice {path} HTTP {st} {str(r)[:200]}')
                got = r.get(key_, []); out += got
                if len(got) < 100: break
                page += 1
            return out
        types = allpages('asset_types', 'asset_types')
        assets = allpages('assets?include=type_fields', 'assets')
        locs = allpages('locations', 'locations')
        products = allpages('products', 'products')
        people = allpages('requesters?include_agents=true', 'requesters')
        try: people += allpages('agents', 'agents')
        except RuntimeError: pass
    # laptop asset types (and their children)
    lap_re = re.compile(setting('FS_LAPTOP_TYPES', r'(?i)laptop|notebook|macbook'))
    lap = {t['id'] for t in types if lap_re.search(str(t.get('name', '')))}
    for _ in range(4):
        lap |= {t['id'] for t in types if t.get('parent_asset_type_id') in lap}
    comp_re = re.compile(setting('FS_COMPUTER_TYPES', r'(?i)computer|desktop|workstation|laptop|notebook|macbook'))
    comp = {t['id'] for t in types if comp_re.search(str(t.get('name', '')))} | lap
    for _ in range(4):
        comp |= {t['id'] for t in types if t.get('parent_asset_type_id') in comp}
    loc = {l['id']: l.get('name', '') for l in locs}
    ppl = {p['id']: (p.get('primary_email') or p.get('email') or '') for p in people}
    prod = {p['id']: p.get('name', '') for p in products}
    assets = [a for a in assets if a.get('asset_type_id') in comp]
    discover('freshservice', assets, f' computer assets ({len(lap)} laptop types)')

    def tf(a, prefix):
        for k, v in (a.get('type_fields') or {}).items():
            if k.startswith(prefix) and v not in (None, ''): return v
        return ''
    out = []
    for a in assets:
        pid = tf(a, 'product_')
        out.append(rec('freshservice', host=tf(a, 'hostname_') or tf(a, 'computer_name_') or a.get('name'),
                       serial=tf(a, 'serial_number_'), model=prod.get(pid, '') if isinstance(pid, int) else str(pid or ''),
                       manufacturer=tf(a, 'vendor_') if isinstance(tf(a, 'vendor_'), str) else '',
                       chassis='laptop' if a.get('asset_type_id') in lap else 'desktop',
                       os=tf(a, 'os_'), user=ppl.get(a.get('user_id'), ''), location=loc.get(a.get('location_id'), ''),
                       extra={'fs_state': str(tf(a, 'asset_state_') or ''), 'fs_tag': a.get('asset_tag') or '', 'fs_name': a.get('name') or '',
                              'fs_acquired': to_ts(tf(a, 'acquisition_date_')), 'fs_warranty_end': to_ts(tf(a, 'warranty_expiry_date_')),
                              'fs_id': a.get('display_id') or a.get('id')}))
    return out, len(assets)


# ------------------------------------------------------------------ age: warranty lookups + model estimates
def load_cache():
    try: return json.load(open(os.path.join(CACHE, 'warranty.json')))
    except Exception: return {}


def save_cache(c):
    try:
        os.makedirs(CACHE, exist_ok=True)
        tmp = os.path.join(CACHE, 'warranty.json.tmp'); json.dump(c, open(tmp, 'w'), indent=0); os.replace(tmp, os.path.join(CACHE, 'warranty.json'))
    except Exception as x: log('WARN could not save warranty cache:', x)


def warranty_lookup(devices, sec):
    cache = load_cache()
    if FIX and os.path.exists(os.path.join(FIX, 'warranty.json')): cache.update(fixture('warranty'))
    limit = int(setting('WARRANTY_LOOKUPS_PER_RUN', '400'))

    def due(s):
        c = cache.get(s)
        return not c or NOW - c.get('checked', 0) > (90 * DAY if c.get('ship') else 7 * DAY)
    dell = [d['serial'] for d in devices if d['vendor'] == 'Dell' and re.fullmatch(r'[A-Z0-9]{7}', d['serial'] or '') and due(d['serial'])]
    lenovo = [d['serial'] for d in devices if d['vendor'] == 'Lenovo' and re.fullmatch(r'[A-Z0-9]{8,10}', d['serial'] or '') and due(d['serial'])]
    de, le = envfile('dell.env'), envfile('lenovo.env')
    if dell and de.get('DELL_CLIENT_ID') and not FIX:
        st, r = http('https://apigtwb2c.us.dell.com/auth/oauth/v2/token', method='POST', headers={'Content-Type': 'application/x-www-form-urlencoded'},
                     data=urllib.parse.urlencode({'grant_type': 'client_credentials', 'client_id': de['DELL_CLIENT_ID'], 'client_secret': de['DELL_CLIENT_SECRET']}))
        if st == 200:
            tok, ok = r['access_token'], 1
            for i in range(0, min(len(dell), limit), 100):
                batch = dell[i:i + 100]
                st, r = http('https://apigtwb2c.us.dell.com/PROD/sbil/eapi/v5/asset-entitlements?servicetags=' + ','.join(batch),
                             headers={'Authorization': f'Bearer {tok}'})
                if st != 200: log('WARN Dell warranty HTTP', st, str(r)[:200]); ok = 0; break
                for a in r if isinstance(r, list) else []:
                    s = str(a.get('serviceTag', '')).upper()
                    ends = [to_ts(x.get('endDate')) for x in a.get('entitlements') or []]
                    cache[s] = {'vendor': 'Dell', 'ship': to_ts(a.get('shipDate')), 'warranty_end': max(ends) if ends else 0,
                                'product': a.get('productLineDescription') or '', 'checked': NOW, 'invalid': bool(a.get('invalid'))}
            sec['dell_warranty'] = ok
        else: log('WARN Dell token HTTP', st, str(r)[:200]); sec['dell_warranty'] = 0
    if lenovo and le.get('LENOVO_CLIENT_ID') and not FIX:
        ok = 1
        for s in lenovo[:limit]:
            st, r = http('https://supportapi.lenovo.com/v2.5/warranty?Serial=' + urllib.parse.quote(s), headers={'ClientID': le['LENOVO_CLIENT_ID']})
            if st != 200: log('WARN Lenovo warranty HTTP', st, str(r)[:200]); ok = 0; break
            a = r[0] if isinstance(r, list) and r else r if isinstance(r, dict) else {}
            ends = [to_ts(w.get('End')) for w in a.get('Warranty') or []]
            starts = [to_ts(w.get('Start')) for w in a.get('Warranty') or [] if to_ts(w.get('Start'))]
            cache[s] = {'vendor': 'Lenovo', 'ship': to_ts(a.get('Shipped')) or to_ts(a.get('Purchased')) or (min(starts) if starts else 0),
                        'warranty_end': max(ends) if ends else 0, 'product': a.get('Product') or '', 'checked': NOW}
            time.sleep(0.3)
        sec['lenovo_warranty'] = ok
    if not FIX: save_cache(cache)
    return cache


LENOVO_MTM_YEAR = {  # first 3 characters of the Lenovo machine type (PDQ reports e.g. '20VXS0G400') -> approx. launch year (+/- 1)
    '20L': 2018, '20M': 2018, '20N': 2019, '20Q': 2019, '20R': 2020, '20S': 2020, '20T': 2020, '20U': 2021, '20V': 2021, '20W': 2021,
    '20X': 2021, '20Y': 2021, '21A': 2022, '21B': 2022, '21C': 2022, '21D': 2022, '21E': 2023, '21F': 2023, '21G': 2023, '21H': 2023,
    '21J': 2024, '21K': 2024, '21L': 2024, '21M': 2024, '21N': 2024, '21Q': 2025, '21R': 2025, '21S': 2025, '21T': 2025}


def model_year(manufacturer, model):
    """Best guess at the launch year from the model name (only used when nothing better is known). Returns (year, how)."""
    m = f'{manufacturer} {model}'.strip()
    est = 'estimated from model'
    x = re.search(r'(?i)latitude\s+E\d\d(\d)0\b', m)                       # Latitude E7240 -> 2013, E7470 -> 2016
    if x: return 2009 + int(x.group(1)), est
    x = re.search(r'(?i)latitude\s+(\d)(\d)(\d)0\b', m)                    # Latitude 5420 -> 2021, 7490 -> 2018
    if x:
        d = int(x.group(3))
        return (2019 + d if d <= 6 else 2009 + d), est
    if re.search(r'(?i)\bdell pro\b', m): return 2025, est                  # Dell Pro 14 / Pro 7 13 (2025 rebrand)
    x = re.search(r'(?i)xps\s*(?:13\s*)?93(\d)\d', m)                       # XPS 13 9310 -> 2020, 9320 -> 2022, 9340 -> 2024
    if x: return {0: 2020, 1: 2020, 2: 2022, 3: 2023, 4: 2024, 5: 2025}.get(int(x.group(1)), 0), est
    x = re.search(r'(?i)vostro\s+\d\d(\d)0\b', m)                          # Vostro 3520 -> 2022
    if x: return 2020 + int(x.group(1)), est
    x = re.search(r'(?i)precision\s+[357][5-7](\d)\d\b', m)                 # Precision 3581 / 5680 -> 2023
    if x: return 2015 + int(x.group(1)), est
    x = re.search(r'(?i)(?:thinkpad\s+)?(T|X|L|E|P)1[3-6]s?\s*(?:Gen\s*(\d+))', m)   # T14 Gen 2 -> 2021, L14/E14 Gen 1 -> 2020
    if x: return 2019 + int(x.group(2)), est
    x = re.search(r'(?i)X1\s+(?:Carbon|Yoga)\s+(?:Gen\s*)?(\d+)', m)          # X1 Carbon Gen 9 -> 2021
    if x: return 2012 + int(x.group(1)), est
    x = re.search(r'(?i)thinkpad\s+[TLEXP](\d)(\d)0s?\b', m)                 # T480 -> 2018, T490 -> 2019
    if x: return 2010 + int(x.group(2)), est
    if re.search(r'(?i)lenovo', manufacturer):
        x = re.match(r'^\s*(2[01][A-Z])[A-Z0-9]{1}', str(model).upper())      # machine type 20VX / 21AH ...
        if x and x.group(1) in LENOVO_MTM_YEAR: return LENOVO_MTM_YEAR[x.group(1)], 'estimated from Lenovo machine type'
    if re.search(r'(?i)(probook|elitebook)\s+\d\s+G\d+[ai]\b', m): return 2024 + int(re.search(r'G(\d+)', m).group(1)), est  # 2025 naming
    x = re.search(r'(?i)(?:elitebook|probook|zbook).*?G(\d+)', m)             # HP 840 G8 -> ~2021
    if x: return 2013 + int(x.group(1)), est
    x = re.search(r'(?i)surface (?:laptop|pro|book)\s*(\d+)', m)
    if x: return {1: 2017, 2: 2018, 3: 2019, 4: 2021, 5: 2022, 6: 2024, 7: 2024}.get(int(x.group(1)), 0), est
    x = re.search(r'(?i)macbook\w*\s*\(?.*?(20\d\d)', m)
    if x: return int(x.group(1)), est
    return 0, ''


# ------------------------------------------------------------------ classification
LAPTOP_CHASSIS = re.compile(r'(?i)laptop|notebook|portable|convertible|detachable|tablet|2.?in.?1|hand.?held|sub.?notebook|^(8|9|10|14|30|31|32)$|mobile')
DESKTOP_CHASSIS = re.compile(r'(?i)desktop|tower|mini|all.?in.?one|workstation|^(3|4|5|6|7|13|15|16|35|36)$')
SERVER_CHASSIS = re.compile(r'(?i)server|rack|blade|virtual|^(17|23|28)$')
LAPTOP_MODEL = re.compile(r'(?i)latitude|thinkpad|thinkbook|elitebook|probook|zbook (firefly|studio|power)|surface (laptop|pro|book|go)|'
                          r'xps 1[3-7]|macbook|ideapad|yoga|vostro 1[3-6]|inspiron 1[3-7]|precision (35|55|57|75|77)\d0|dell pro 1[3-6]|'
                          r'expertbook|travelmate|dynabook|portege|tecra|galaxy book|\blaptop\b|notebook')
DESKTOP_MODEL = re.compile(r'(?i)optiplex|thinkcentre|elitedesk|prodesk|precision (3[4-9]|5[89]|7[89])\d0 tower|precision t\d|vostro (3[0-9]{3}|desktop)|'
                           r'imac|mac mini|mac pro|tower|desktop|all.?in.?one|nuc|thinkstation')
VM_MODEL = re.compile(r'(?i)virtual|vmware|hyper-v|kvm|qemu|xen|parallels|poweredge|proliant')


def classify(cluster):
    recs = cluster['records']
    if any(re.search(r'(?i)server', r['os']) for r in recs) or any(VM_MODEL.search(r['model']) for r in recs):
        return 'server/VM', 'OS or model'
    for src in ('intune', 'pdq', 'xensam', 'freshservice'):
        for r in recs:
            if r['source'] == src and r['chassis']:
                if SERVER_CHASSIS.search(r['chassis']): return 'server/VM', f'chassis ({LABEL[src]})'
                if LAPTOP_CHASSIS.search(r['chassis']): return 'laptop', f'chassis ({LABEL[src]})'
                if DESKTOP_CHASSIS.search(r['chassis']): return 'desktop', f'chassis ({LABEL[src]})'
    models = [r['model'] for r in recs if r['model']]
    if any(LAPTOP_MODEL.search(m) for m in models): return 'laptop', 'model name'
    if any(DESKTOP_MODEL.search(m) for m in models): return 'desktop', 'model name'
    for r in recs:
        if r['source'] == 'ad' and r['ou']:
            if re.search(LAPTOP_OU_RE, 'OU=x,' + r['ou']): return 'laptop', 'AD OU'
            if re.search(DESKTOP_OU_RE, 'OU=x,' + r['ou']): return 'desktop', 'AD OU'
    host = cluster['host']
    if host and re.search(LAPTOP_NAME_RE, host): return 'laptop', 'hostname pattern'
    if host and re.search(DESKTOP_NAME_RE, host): return 'desktop', 'hostname pattern'
    if any(r['source'] == 'trend' and re.search(r'(?i)server', r.get('trend_type', '')) for r in recs): return 'server/VM', 'Trend type'
    return 'unknown', 'no chassis/model evidence'


# ------------------------------------------------------------------ main
def main():
    SEC, RAW, records = {}, {}, []
    for src, fn in (('ad', load_ad), ('pdq', load_pdq), ('xensam', load_xensam), ('ems', load_ems), ('trend', load_trend), ('heimdal', load_heimdal),
                    ('intune', load_intune), ('freshservice', load_freshservice)):
        try:
            rs, n = fn(); records += rs; RAW[src] = n; SEC[src] = 1
            log(f'{src}: {n} records')
        except Exception as x:
            SEC[src] = 0; log(f'WARN {src} skipped: {x}')
            if DISCOVER: DISC[src] = f'FAILED: {x}'
    if DISCOVER:
        for s in SOURCES: print(f'== {s}: {DISC.get(s, "not run")}')
        print('\nIf a source shows the wrong field names, add them to the pick(...) lists in the loader for that source.')
        return

    # ---- union-find on hostname and serial
    parent = list(range(len(records)))

    def find(i):
        while parent[i] != i: parent[i] = parent[parent[i]]; i = parent[i]
        return i

    def union(a, b): parent[find(a)] = find(b)
    seen = {}
    for i, r in enumerate(records):
        for key in ([('h', r['host'])] if r['host'] else []) + ([('s', r['serial'])] if r['serial'] else []):
            if key in seen: union(i, seen[key])
            else: seen[key] = i
    groups = {}
    for i, r in enumerate(records):
        if r['host'] or r['serial']: groups.setdefault(find(i), []).append(r)

    PRIO = ['ad', 'pdq', 'intune', 'xensam', 'ems', 'trend', 'freshservice']
    devices = []
    for recs in groups.values():
        by = {s: [r for r in recs if r['source'] == s] for s in SOURCES}
        best = lambda field, order=PRIO: next((r[field] for s in order for r in sorted(by[s], key=lambda r: -r['last_seen']) if r[field]), '')
        host = best('host')
        hw_serials = {r['serial'] for r in recs if r['serial'] and r['source'] != 'freshservice'}
        serial = best('serial', ['pdq', 'intune', 'xensam', 'ems', 'trend', 'freshservice', 'ad'])
        manufacturer = best('manufacturer', ['pdq', 'intune', 'xensam', 'ems', 'freshservice', 'trend'])
        model = best('model', ['pdq', 'intune', 'xensam', 'ems', 'freshservice', 'trend'])
        vendor = 'Dell' if re.search(r'(?i)dell', manufacturer + model) or re.search(r'(?i)latitude|optiplex|precision|xps|vostro', model) \
            else 'Lenovo' if re.search(r'(?i)lenovo|thinkpad|thinkcentre|ideapad', manufacturer + model) \
            else 'HP' if re.search(r'(?i)\bhp\b|hewlett', manufacturer) else 'Microsoft' if re.search(r'(?i)microsoft', manufacturer) \
            else 'Apple' if re.search(r'(?i)apple', manufacturer) else (manufacturer.split()[0].title() if manufacturer else '')
        d = {'records': recs, 'by': by, 'host': host or serial, 'serial': serial, 'manufacturer': manufacturer, 'model': model, 'vendor': vendor,
             'os': best('os', ['intune', 'pdq', 'ad', 'xensam', 'ems', 'trend', 'freshservice'])}
        d['class'], d['class_reason'] = classify(d)
        d['seen'] = {s: max([r['last_seen'] for r in by[s]] or [0]) for s in SOURCES}
        d['in'] = {s: bool(by[s]) for s in SOURCES}
        d['last_seen'] = max([d['seen'][s] for s in AGENTS + ['ad']] or [0])
        d['agent_last_seen'] = max([d['seen'][s] for s in AGENTS] or [0])
        age = NOW - d['last_seen'] if d['last_seen'] else None
        d['status'] = 'Not seen' if age is None else 'Active' if age <= ACTIVE_DAYS * DAY else 'Stale' if age <= DORMANT_DAYS * DAY else 'Dormant'
        # ---- who: last logged-on (agents, most recent) vs assigned (Freshservice / Intune primary)
        logon = sorted([(r['last_seen'], r['user']) for s in ('pdq', 'xensam', 'ems', 'trend', 'heimdal') for r in by[s] if r['user']], reverse=True)
        d['user'] = logon[0][1] if logon else ''
        assigned = next((r['user'] for s in ('freshservice', 'intune') for r in by[s] if r['user']), '') or \
            next((r.get('xensam_primary', '') for r in by['xensam'] if r.get('xensam_primary')), '')
        d['assigned'] = assigned
        who = d['user'] or assigned
        u = AD_USERS.get(who, {})
        d['display_name'] = u.get('name', '')
        d['department'] = u.get('department', '')
        d['user_disabled'] = u.get('disabled', False)
        # ---- where: register location > user's AD office > AD computer OU > Xensam location > IP subnet
        fs_loc = best('location', ['freshservice'])
        office = u.get('office') or u.get('city') or ''
        ou = best('ou', ['ad'])
        ou_site = next((o[3:] for o in ou.split(',') if o and not re.search(OU_GENERIC, o[3:])), '') if ou else ''
        x_loc = best('location', ['xensam'])
        desc_loc = best('location', ['ad', 'pdq'])
        pre = (host or '').split('-')[0] if '-' in (host or '') else ''
        prefix_site = NAME_PREFIX.get(pre, f'{pre} (site code)' if re.fullmatch(r'[A-Z]{2,3}', pre) else '')
        ip = best('ip', ['ems', 'pdq', 'trend', 'heimdal', 'xensam'])
        subnet_site = ''
        try:
            ipa = ipaddress.ip_address(ip.split(',')[0].strip()) if ip else None
            subnet_site = next((n for net, n in SITE_SUBNETS if ipa and ipa in net), '')
        except ValueError: pass
        if x_loc and re.fullmatch(setting('XENSAM_COARSE_ORGS', r'(?i)africa|cabi|global|asia|europe|americas'), x_loc) and prefix_site and '(site code)' not in prefix_site:
            x_loc = ''                                                # Xensam only knows the region - the hostname prefix gives the country
        for val, srcname in ((fs_loc, 'Freshservice'), (office, 'AD user office'), (desc_loc, 'AD computer description'), (x_loc, 'Xensam'),
                             (subnet_site, 'IP subnet'), (prefix_site, 'hostname prefix'), (ou_site, 'AD OU')):
            if val: d['location'], d['location_source'] = val, srcname; break
        else: d['location'], d['location_source'] = 'Unknown', ''
        d['country'] = u.get('country', '')
        d['ip'] = ip
        d['fs_state'] = best('fs_state', ['freshservice'])
        d['fs_tag'] = best('fs_tag', ['freshservice'])
        d['ad_disabled'] = any(r.get('ad_disabled') for r in by['ad'])
        d['first_seen'] = min([r['first_seen'] for r in recs if r['first_seen']] or [0])
        d['fs_acquired'] = max([r.get('fs_acquired', 0) for r in by['freshservice']] or [0])
        d['fs_warranty_end'] = max([r.get('fs_warranty_end', 0) for r in by['freshservice']] or [0])
        d['dupes'] = [LABEL[s] for s in SOURCES if len({r['host_raw'].upper() + r['serial'] for r in by[s]}) > 1]
        d['serial_conflict'] = len(hw_serials) > 1
        d['other_names'] = sorted({f"{LABEL[r['source']]}={r['host']}" for r in recs if r['host'] and r['host'] != host and r['source'] != 'freshservice'})
        devices.append(d)

    # ---- age
    cache = warranty_lookup([d for d in devices if d['class'] in ('laptop', 'unknown')
                             and not any(r.get('pdq_ship') or r.get('pdq_wstart') for r in d['by']['pdq'])
                             and not any(r.get('xensam_wstart') for r in d['by']['xensam'])], SEC)
    for d in devices:
        w = cache.get(d['serial'] or '', {})
        my, my_how = model_year(d['manufacturer'], d['model'])
        p_ship = max([r.get('pdq_ship', 0) for r in d['by']['pdq']] or [0])
        p_start = max([r.get('pdq_wstart', 0) for r in d['by']['pdq']] or [0])
        p_end = max([r.get('pdq_wend', 0) for r in d['by']['pdq']] or [0])
        x_start = max([r.get('xensam_wstart', 0) for r in d['by']['xensam']] or [0])
        x_end = max([r.get('xensam_wend', 0) for r in d['by']['xensam']] or [0])
        x_buy = max([r.get('xensam_purchase', 0) for r in d['by']['xensam']] or [0])
        if p_ship: d['purchased'], d['age_source'] = p_ship, 'PDQ ship date'
        elif p_start: d['purchased'], d['age_source'] = p_start, 'PDQ warranty start'
        elif x_buy: d['purchased'], d['age_source'] = x_buy, 'Xensam purchase date'
        elif x_start: d['purchased'], d['age_source'] = x_start, 'Xensam warranty start'
        elif w.get('ship'): d['purchased'], d['age_source'] = w['ship'], f"{w.get('vendor', '')} warranty API"
        elif d['fs_acquired']: d['purchased'], d['age_source'] = d['fs_acquired'], 'Freshservice acquisition date'
        elif my: d['purchased'], d['age_source'] = datetime(my, 7, 1, tzinfo=timezone.utc).timestamp(), my_how
        elif p_end and WARRANTY_TERM: d['purchased'], d['age_source'] = p_end - WARRANTY_TERM * 365.25 * DAY, f'PDQ warranty end minus {WARRANTY_TERM:g} yrs'
        elif d['first_seen']: d['purchased'], d['age_source'] = d['first_seen'], 'first seen (AD/Intune/PDQ)'
        else: d['purchased'], d['age_source'] = 0, ''
        d['warranty_end'] = p_end or x_end or w.get('warranty_end') or d['fs_warranty_end'] or 0
        d['age_days'] = (NOW - d['purchased']) / DAY if d['purchased'] else None
        d['replace_due'] = d['purchased'] + REPLACE_YEARS * 365.25 * DAY if d['purchased'] else 0

    # ---- gaps and issues
    def best_label(d):
        return next((LABEL[s_] for s_ in ['ad', 'pdq', 'intune', 'xensam', 'ems', 'trend'] if any(r['host'] == d['host'] for r in d['by'][s_])), '')
    # Cumulative-update level. 24H2/25H2/26H2 share one servicing branch (same UBR each month), so they are compared together.
    # UBRs within CU_GAP of each other are treated as the same month (out-of-band fixes); the newest month held by
    # at least CU_MIN_DEVICES laptops/desktops seen this week is 'this month', the one before it 'last month'.
    def branch(b): return 'ge' if b in (26100, 26200, 26300) else str(b)
    cu_seen = {}
    for d in devices:
        if d['class'] == 'server/VM': continue
        r0 = max(d['by']['pdq'], key=lambda r: r['last_seen'], default=None)
        if r0 and r0.get('pdq_build') and r0.get('pdq_ubr') and r0['last_seen'] > NOW - 7 * DAY:
            cu_seen.setdefault(branch(r0['pdq_build']), []).append(r0['pdq_ubr'])
    CU_MIN, CU_GAP = int(setting('CU_MIN_DEVICES', '3')), int(setting('CU_GAP', '60'))
    CU_LEVELS = {}                                                       # branch -> [this month's lowest UBR, last month's lowest UBR]
    for br, ubrs in cu_seen.items():
        months = []
        for u in sorted(set(ubrs)):
            if months and u - months[-1][-1] <= CU_GAP: months[-1].append(u)
            else: months.append([u])
        months = [m_ for m_ in months if sum(ubrs.count(u) for u in m_) >= CU_MIN]
        if months: CU_LEVELS[br] = [months[-1][0], months[-2][0] if len(months) > 1 else 0, months[-1][-1]]
    CU_LATEST = {br: v[2] for br, v in CU_LEVELS.items()}
    log('cumulative update levels per branch [this month, last month, newest]:', CU_LEVELS)
    # a tool only counts as 'missing' a laptop if it worked this run and is actually rolled out (e.g. Intune with 13 devices is not)
    act_l = [d for d in devices if d['class'] == 'laptop' and d['status'] == 'Active']
    MIN_COV = float(setting('MIN_COVERAGE_PERCENT', '25')) / 100
    DEPLOYED = {s for s in SOURCES if SEC.get(s) and act_l and sum(d['in'][s] for d in act_l) >= MIN_COV * len(act_l)}
    log('tools counted for gaps:', sorted(LABEL[s] for s in DEPLOYED), '| not counted:', sorted(LABEL[s] for s in SOURCES if s not in DEPLOYED))
    for d in devices:
        active = d['status'] == 'Active'
        missing = [LABEL[s] for s in SOURCES if s in DEPLOYED and not d['in'][s] and (active or s == 'freshservice')]
        d['missing'] = missing
        iss = []
        if 'freshservice' in DEPLOYED and not d['in']['freshservice'] and active: iss.append('Not in asset register')
        if d['in']['freshservice'] and not any(d['in'][s] for s in AGENTS + ['ad']): iss.append('In register only - never seen')
        if active and re.search(r'(?i)retired|disposed|stock|missing|lost|stolen', d['fs_state']): iss.append(f"Register says {d['fs_state']} but active")
        if d['status'] == 'Dormant' and re.search(r'(?i)in use|assigned|deployed', d['fs_state']): iss.append('Register says in use, not seen 90d+ (lost?)')
        # required agents: ok = checked in within ACTIVE_DAYS, silent = in the console but quiet, missing = not in the console, unknown = console not read this run
        d['agents'] = {}
        for a in REQUIRED:
            if not SEC.get(a): d['agents'][a] = 'unknown'
            elif not d['in'][a]: d['agents'][a] = 'missing'
            elif d['seen'][a] > NOW - ACTIVE_DAYS * DAY: d['agents'][a] = 'ok'
            else: d['agents'][a] = 'silent'
        if active and d['class'] == 'laptop':
            miss = [LABEL[a] for a in REQUIRED if d['agents'][a] == 'missing']
            quiet = [LABEL[a] for a in REQUIRED if d['agents'][a] == 'silent']
            if miss: iss.append('Missing required agent: ' + ', '.join(miss))
            if quiet: iss.append('Required agent silent 30d+: ' + ', '.join(quiet))
        if active and SEC.get('ad') and not d['in']['ad'] and not d['in']['intune']: iss.append('Not domain/Intune joined')
        if d['in']['ad'] and not d['agent_last_seen'] and d['status'] in ('Stale', 'Dormant', 'Not seen'): iss.append('Stale AD object (no agents)')
        if d['ad_disabled'] and d['agent_last_seen'] > NOW - ACTIVE_DAYS * DAY: iss.append('AD account disabled but agents active')
        if d['user_disabled']: iss.append("User's AD account disabled (leaver?)")
        cu, ca = AD_USERS.get(d['user'], {}).get('sam'), AD_USERS.get(d['assigned'], {}).get('sam')
        if cu and ca and cu != ca: iss.append('Used by someone other than assigned user')   # only when both resolve in AD (usernames come in different formats)
        if d['serial_conflict']: iss.append('Serial conflict (hostname reused?)')
        if d['other_names']: iss.append('Named differently in ' + ', '.join(d['other_names'][:3]))
        if d['dupes']: iss.append('Duplicate in ' + '/'.join(d['dupes']))
        if d['age_days'] and d['age_days'] > REPLACE_YEARS * 365.25: iss.append(f'Older than {REPLACE_YEARS:g} years')
        if d['warranty_end'] and d['warranty_end'] < NOW and active: iss.append('Out of warranty')
        if d['location'] == 'Unknown': iss.append('Location unknown')
        if d['class'] == 'laptop' and d['host']:
            nm = re.fullmatch(r'([A-Z]{2,3})-([A-Z0-9]{5,12})-[LD]', d['host'])
            if not nm: iss.append('Non-standard hostname')
            elif d['serial'] and d['vendor'] == 'Dell' and nm.group(2) != d['serial']: iss.append('Hostname tag does not match serial')
        d['issues'] = iss
        # ---- where the tools disagree about this laptop
        dis = []
        if d['other_names']: dis.append('Name: ' + ', '.join([f"{best_label(d)}={d['host']}"] + d['other_names'][:3]))
        canon = lambda u: AD_USERS.get(u, {}).get('sam', u)
        recent_users = {}
        for s_ in ('pdq', 'xensam', 'ems', 'trend', 'heimdal'):
            for r in d['by'][s_]:
                if r['user'] and r['last_seen'] > NOW - ACTIVE_DAYS * DAY: recent_users.setdefault(canon(r['user']), set()).add(LABEL[s_])
        if len(recent_users) > 1 and AD_USERS:          # only trusted once AD can match username formats
            dis.append('User: ' + ', '.join(f"{'/'.join(sorted(v))}={k}" for k, v in sorted(recent_users.items())))
        if d['agent_last_seen'] > NOW - 7 * DAY:
            stale = [f"{LABEL[s_]} {int((NOW - d['seen'][s_]) / DAY)}d" for s_ in AGENTS if d['in'][s_] and 0 < d['seen'][s_] < NOW - ACTIVE_DAYS * DAY]
            if stale: dis.append('Agent not checking in: ' + ', '.join(stale)); iss.append('Agent not checking in (' + ', '.join(stale) + ')')
        if d['serial_conflict']: dis.append('Serial: ' + ', '.join(sorted({f"{LABEL[r['source']]}={r['serial']}" for r in d['records'] if r['serial'] and r['source'] != 'freshservice'})))
        if d['dupes']: dis.append('Duplicate records in ' + '/'.join(d['dupes']))
        if d['status'] == 'Active' and d['missing']: dis.append('Missing from ' + ', '.join(d['missing']))
        d['disagree'] = dis
        # ---- software alignment + helpdesk actions (P1 security, P2 agents, P3 records, P4 tidy-up)
        b_ = [r.get(k, 0) for k in ('pdq_build', 'ems_build', 'trend_build') for s_ in ('pdq', 'ems', 'trend') for r in d['by'][s_] if r.get(k)]
        ad_b = [os_build(r['os']) or os_build(r.get('ad_osver')) for r in d['by']['ad']]
        d['build'] = (b_ or [0])[0] or max(ad_b or [0])
        d['os_release'] = os_release(d['build']) or (d['os'][:40] if d['os'] else 'Unknown')
        pr_ = sorted(d['by']['pdq'], key=lambda r: -r['last_seen'])
        d['edition'] = next((re.sub(r'(?i)^microsoft windows \d+\s*', '', r.get('pdq_osname', '')) for r in pr_ if r.get('pdq_osname')), '') or \
            next((re.sub(r'(?i)^windows \d+\s*', '', r['os']) for r in d['by']['ad'] if r['os']), '')
        d['os_supported'], d['os_eos'] = win_support(d['build'], d['edition'])
        d['ubr'] = next((r.get('pdq_ubr', 0) for r in pr_ if r.get('pdq_ubr')), 0)
        lv = CU_LEVELS.get(branch(d['build']), [0, 0, 0])
        d['cu_latest'] = lv[2]
        d['cu_behind'] = bool(d['ubr'] and lv[1] and d['ubr'] < lv[1])            # missed last month's update too -> over the 14-day limit
        d['cu_this_month'] = bool(d['ubr'] and lv[0] and d['ubr'] < lv[0] and not d['cu_behind'])   # only this month's update outstanding
        d['reboot_pending'] = any(r.get('pdq_reboot') and r.get('pdq_boot') and r['pdq_boot'] < NOW - 7 * DAY for r in pr_[:1])
        acts = []
        if d['class'] == 'laptop' and active:
            if d['agents'].get('trend') == 'missing': acts.append(('P1', 'Install Trend XDR agent'))
            if d['agents'].get('ems') == 'missing': acts.append(('P1', 'Install FortiClient'))
            if d['build'] and d['build'] < 22000: acts.append(('P1', 'Upgrade Windows 10 to Windows 11'))
            elif d['os_supported'] == 'no': acts.append(('P1', f"Feature update: {d['os_release'].replace('Windows 11 ', '')} {d['edition'] or ''}".strip() + " is out of support - "
                                                         + ('enablement package to 26H2' if d['build'] in (26100, 26200) else 'full upgrade to 26H2')))
            elif d['os_eos'] and d['os_eos'] < NOW + 90 * DAY: acts.append(('P3', f"Plan feature update - support ends {datetime.fromtimestamp(d['os_eos'], timezone.utc):%d %b %Y}"))
            if d.get('cu_behind'): acts.append(('P1', f"Install cumulative updates - 2+ months behind ({d['build']}.{d['ubr']}, estate has .{d['cu_latest']})"))
            elif d.get('cu_this_month'): acts.append(('P2', f"Install this month's cumulative update within 14 days of release ({d['build']}.{d['ubr']})"))
            if d['reboot_pending']: acts.append(('P2', 'Reboot to finish installing updates (pending 7d+)'))
            if d['agents'].get('pdq') == 'missing': acts.append(('P2', 'Install PDQ Connect agent'))
            if d['agents'].get('heimdal') == 'missing': acts.append(('P2', 'Install Heimdal agent (patching)'))
            for a in REQUIRED:
                if d['agents'].get(a) == 'silent': acts.append(('P2', f'Repair {LABEL[a]} agent (not checking in)'))
            er = [r for r in d['by']['ems'] if r['last_seen'] > NOW - ACTIVE_DAYS * DAY]
            if any(r.get('ems_ver_ok') is False for r in er): acts.append(('P2', 'Update FortiClient version'))
            if any(r.get('ems_av_on') is False for r in er): acts.append(('P1', 'Turn FortiClient AV back on'))
            elif any(r.get('ems_sig_ok') is False for r in er): acts.append(('P2', 'FortiClient AV signatures out of date'))
            if any(re.search(r'(?i)outdated|old|end', r.get('trend_ver_status', '')) for r in d['by']['trend']): acts.append(('P2', 'Update Trend agent'))
            if d['user_disabled']: acts.append(('P2', 'Recover laptop - user has left (AD disabled)'))
            if 'freshservice' in DEPLOYED and not d['in']['freshservice']: acts.append(('P3', 'Add to Freshservice asset register'))
            if re.search(r'(?i)retired|disposed|stock|missing|lost|stolen', d['fs_state']): acts.append(('P3', f"Fix register state ('{d['fs_state']}' but in use)"))
            if SEC.get('ad') and not d['in']['ad'] and not d['in']['intune']: acts.append(('P3', 'Join to the domain'))
            if any(i.startswith(('Non-standard hostname', 'Hostname tag does not match')) for i in iss): acts.append(('P4', 'Rename to standard <site>-<service tag>-L'))
            if d['dupes']: acts.append(('P4', 'Delete duplicate record in ' + '/'.join(d['dupes'])))
        elif d['class'] == 'laptop' and d['status'] == 'Dormant':
            acts.append(('P3', 'Not seen 90d+: locate, or retire (disable AD, remove from consoles, update register)'))
        elif d['class'] == 'laptop' and d['status'] == 'Not seen':
            acts.append(('P3', 'Register only: check it exists, set state (in stock / disposed)'))
        d['actions'] = acts
        d['priority'] = min([p_ for p_, _ in acts] or [''])

    # ---- metrics
    OUT = []

    def esc(v): return str(v if v is not None else '').replace('\\', '\\\\').replace('"', '\\"').replace('\n', ' ').replace('\r', ' ')[:200]

    def m(name, labels, value):
        if value is None: return
        value = round(float(value), 3)
        value = int(value) if value.is_integer() else value
        lab = ','.join(f'{k}="{esc(v)}"' for k, v in labels.items())
        OUT.append(f'laptop_{name}{{{lab}}} {value}' if lab else f'laptop_{name} {value}')

    def os_state(d):
        if d['class'] != 'laptop' or d['status'] != 'Active': return ''
        if d['build'] and d['build'] < 22000: return 'Windows 10'
        if d.get('os_supported') == 'no': return 'Feature update out of support'
        if d.get('cu_behind'): return 'Cumulative updates 2+ months behind'
        if d.get('cu_this_month'): return "This month's update outstanding"
        if d.get('reboot_pending'): return 'Reboot pending 7d+'
        if d.get('os_eos') and d['os_eos'] < NOW + 90 * DAY: return 'Support ends within 90 days'
        if d.get('os_supported') == 'unknown': return 'Unknown OS version - check'
        return 'Compliant'

    def ymd(t): return datetime.fromtimestamp(t, timezone.utc).strftime('%Y-%m-%d') if t else ''
    shown = [d for d in devices if d['class'] != 'server/VM']
    laptops = [d for d in devices if d['class'] == 'laptop']
    for d in shown:
        lab = {'id': d['serial'] or d['host'], 'hostname': d['host'], 'serial': d['serial'], 'class': d['class'], 'class_reason': d['class_reason'],
               'manufacturer': d['vendor'] or d['manufacturer'], 'model': d['model'], 'os': d['os'][:60], 'user': d['user'], 'display_name': d['display_name'],
               'assigned': d['assigned'], 'department': d['department'], 'location': d['location'], 'location_source': d['location_source'],
               'status': d['status'], 'sources': ' '.join(LABEL[s] for s in SOURCES if d['in'][s]), 'source_count': str(sum(d['in'].values())),
               'missing': ', '.join(d['missing']), 'issues': '; '.join(d['issues']), 'disagree': '; '.join(d['disagree']),
               **{f'agent_{a}': d['agents'].get(a, '') for a in REQUIRED},
               'actions': '; '.join(a_ for _, a_ in d.get('actions', [])), 'priority': d.get('priority', ''), 'os_release': d.get('os_release', ''),
               'edition': d.get('edition', ''), 'os_support': {'yes': 'Supported', 'no': 'OUT OF SUPPORT', 'unknown': 'Check'}.get(d.get('os_supported'), ''),
               'os_eos': ymd(d.get('os_eos', 0)), 'patch': (f"{d['build']}.{d['ubr']}" if d.get('ubr') else '') + (' (behind)' if d.get('cu_behind') else ''),
               'os_state': os_state(d),
               'agents_gap': ', '.join(f"{LABEL[a]} {st}" for a, st in d['agents'].items() if st in ('missing', 'silent')), 'register_state': d['fs_state'], 'asset_tag': d['fs_tag'],
               'purchased': ymd(d['purchased']), 'age_source': d['age_source'], 'warranty_end': ymd(d['warranty_end']),
               **{s: ('yes' if d['in'][s] else 'no') for s in SOURCES}}
        m('device_last_seen_timestamp', lab, d['last_seen'] or 0)
        if d['age_days'] is not None: m('device_age_years', lab, d['age_days'] / 365.25)
        if d['replace_due']: m('device_replace_due_timestamp', lab, d['replace_due'])
        for s in SOURCES:
            if d['seen'][s]: m('device_source_last_seen_timestamp', {'id': lab['id'], 'hostname': d['host'], 'source': LABEL[s]}, d['seen'][s])
    for cls in sorted({d['class'] for d in devices}):
        for st in ('Active', 'Stale', 'Dormant', 'Not seen'):
            m('devices', {'class': cls, 'status': st}, sum(1 for d in devices if d['class'] == cls and d['status'] == st))
    for s in SOURCES:
        m('source_records', {'source': LABEL[s]}, RAW.get(s, 0))
        m('source_laptops', {'source': LABEL[s]}, sum(1 for d in laptops if d['in'][s]))
        m('source_laptops_active', {'source': LABEL[s]}, sum(1 for d in laptops if d['in'][s] and (
            d['seen'][s] > NOW - ACTIVE_DAYS * DAY if s != 'freshservice' else d['status'] == 'Active')))
        m('source_missing_active', {'source': LABEL[s]}, sum(1 for d in laptops if d['status'] == 'Active' and not d['in'][s]))
        m('source_counted', {'source': LABEL[s]}, 1 if s in DEPLOYED else 0)
        m('source_only', {'source': LABEL[s]}, sum(1 for d in laptops if d['in'][s] and sum(d['in'].values()) == 1))
        m('source_duplicates', {'source': LABEL[s]}, sum(1 for d in laptops if LABEL[s] in d['dupes']))
    act = [d for d in laptops if d['status'] == 'Active']
    for a in REQUIRED:
        for st in ('ok', 'silent', 'missing', 'unknown'):
            m('required_agent', {'agent': LABEL[a], 'state': st}, sum(1 for d in act if d['agents'].get(a) == st))
    m('required_all_ok', {}, sum(1 for d in act if all(d['agents'].get(a) == 'ok' for a in REQUIRED)))
    m('required_any_missing', {}, sum(1 for d in act if any(d['agents'].get(a) == 'missing' for a in REQUIRED)))
    m('required_any_silent', {}, sum(1 for d in act if any(d['agents'].get(a) == 'silent' for a in REQUIRED)))
    m('required_agents_list', {'agents': ', '.join(LABEL[a] for a in REQUIRED)}, len(REQUIRED))
    acts_c = {}
    for d in laptops:
        for p_, a_ in d['actions']:
            k = (p_, re.sub(r'\s+', ' ', re.sub(r"\(.*\)|'.*'|in .*$", '', a_)).strip() if a_.startswith(('Update Windows 11', 'Fix register', 'Delete duplicate')) else a_)
            acts_c[k] = acts_c.get(k, 0) + 1
    for (p_, a_), v in acts_c.items(): m('helpdesk_action', {'priority': p_, 'action': a_}, v)
    for p_ in ('P1', 'P2', 'P3', 'P4'): m('helpdesk_laptops_by_priority', {'priority': p_}, sum(1 for d in laptops if d['priority'] == p_))
    m('helpdesk_aligned', {}, sum(1 for d in act if not any(p_ in ('P1', 'P2', 'P3') for p_, _ in d['actions'])))
    m('helpdesk_open_actions', {}, sum(len(d['actions']) for d in laptops))
    combos = {}                              # one slice per combination of gaps, for the pie chart
    for d in act:
        miss = [LABEL[a] for a in REQUIRED if d['agents'].get(a) == 'missing']
        quiet = [LABEL[a] for a in REQUIRED if d['agents'].get(a) == 'silent']
        key = 'All agents OK' if not miss and not quiet else ' + '.join(
            ([f"No {'/'.join(miss)}"] if miss else []) + ([f"{'/'.join(quiet)} silent"] if quiet else []))
        if all(d['agents'].get(a) == 'unknown' for a in REQUIRED): key = 'Unknown (consoles not read)'
        combos[key] = combos.get(key, 0) + 1
    for k, v in combos.items(): m('agent_combo', {'combo': k}, v)
    for a in REQUIRED:                       # variance between consoles: has agent A (in its console) but missing from console B
        for b in REQUIRED:
            if a != b:
                m('agent_variance', {'has': LABEL[a], 'lacks': LABEL[b]},
                  sum(1 for d in act if d['agents'].get(a) in ('ok', 'silent') and d['agents'].get(b) == 'missing'))
    for n in range(1, len(SOURCES) + 1): m('active_by_source_count', {'sources': str(n)}, sum(1 for d in act if sum(d['in'].values()) == n))

    def count(rows, key, name, lab):
        c = {}
        for d in rows:
            for k in (key(d) if isinstance(key(d), list) else [key(d)]): c[k] = c.get(k, 0) + 1
        for k, v in sorted(c.items(), key=lambda x: -x[1])[:60]: m(name, {lab: k or '(none)'}, v)
    count(act, lambda d: d['location'], 'active_by_location', 'location')
    count(act, lambda d: d['os_release'] or 'Unknown', 'active_by_os_release', 'release')
    count(act, os_state, 'os_compliance', 'state')
    for (rel, ed, sup), n in sorted({(d['os_release'] or 'Unknown', d.get('edition') or '?', d.get('os_supported', 'unknown')): 0 for d in act}.items()):
        m('os_release_support', {'release': rel, 'edition': ed, 'supported': sup},
          sum(1 for d in act if (d['os_release'] or 'Unknown', d.get('edition') or '?', d.get('os_supported', 'unknown')) == (rel, ed, sup)))
    for br, v in CU_LEVELS.items():
        rel = '24H2 / 25H2 / 26H2' if br == 'ge' else os_release(int(br))
        m('latest_cu_in_estate', {'branch': br, 'release': rel}, v[2])
        m('cu_count', {'branch': br, 'release': rel, 'level': 'this month'}, sum(1 for d in act if branch(d['build']) == br and d.get('ubr') and d['ubr'] >= v[0]))
        m('cu_count', {'branch': br, 'release': rel, 'level': 'last month'}, sum(1 for d in act if branch(d['build']) == br and d.get('cu_this_month')))
        m('cu_count', {'branch': br, 'release': rel, 'level': '2+ months behind'}, sum(1 for d in act if branch(d['build']) == br and d.get('cu_behind')))
    count(act, lambda d: d['department'] or 'Unknown', 'active_by_department', 'department')
    count(act, lambda d: f"{d['vendor']} {d['model']}".strip() or 'Unknown', 'active_by_model', 'model')
    count(act, lambda d: re.sub(r'(?i)^microsoft ', '', d['os'])[:40] or 'Unknown', 'active_by_os', 'os')
    count([d for d in laptops if d['status'] != 'Dormant'], lambda d: [x.split(':')[0] for x in d['disagree'] if not x.startswith('Missing')] or ['(none)'],
          'disagree_devices', 'type')
    count([d for d in laptops if d['status'] != 'Dormant'], lambda d: [re.sub(r'^(Named differently|Duplicate|Register says|Agent not checking in) .*', r'\1', i).split(':')[0] for i in d['issues']] or ['(none)'],
          'issue_devices', 'issue')

    def band(d):
        if d['age_days'] is None: return 'Unknown'
        y = d['age_days'] / 365.25
        return '0-1 yrs' if y < 1 else '1-2 yrs' if y < 2 else '2-3 yrs' if y < 3 else '3-4 yrs' if y < 4 else '4-5 yrs' if y < 5 else '5-6 yrs' if y < 6 else '6+ yrs'
    count(act, band, 'active_by_age_band', 'band')
    count(act, lambda d: d['age_source'] or 'Unknown', 'active_by_age_source', 'age_source')
    this_year = datetime.now(timezone.utc).year
    count(act, lambda d: ('Overdue' if d['replace_due'] < NOW else str(datetime.fromtimestamp(d['replace_due'], timezone.utc).year)) if d['replace_due'] else 'Unknown',
          'active_replace_due_by_year', 'year')
    m('active_replace_overdue', {}, sum(1 for d in act if d['replace_due'] and d['replace_due'] < NOW))
    for y in range(this_year, this_year + 5):                     # replacement forecast (laptops reaching REPLACE_YEARS in each quarter)
        for q in range(4):
            qs = datetime(y, 3 * q + 1, 1, tzinfo=timezone.utc).timestamp()
            qe = datetime(y + (q == 3), (3 * q + 3) % 12 + 1, 1, tzinfo=timezone.utc).timestamp()
            m('active_replace_due_by_quarter', {'quarter': f'{y} Q{q + 1}'}, sum(1 for d in act if qs <= d['replace_due'] < qe and d['replace_due'] >= NOW))
    m('replacement_years', {}, REPLACE_YEARS)
    m('active_days', {}, ACTIVE_DAYS)
    for s, v in SEC.items(): m('section_ok', {'section': s}, v)
    up = 1 if sum(SEC.get(s, 0) for s in SOURCES) >= 2 else 0
    m('up', {}, up); m('collector_last_run_timestamp', {}, int(time.time()))

    if CSVOUT:
        cols = ['hostname', 'serial', 'class', 'class_reason', 'status', 'last_seen', 'manufacturer', 'model', 'os', 'user', 'display_name', 'assigned',
                'department', 'location', 'location_source', 'country', 'ip', 'asset_tag', 'register_state', 'purchased', 'age_years', 'age_source',
                'replace_due', 'warranty_end', 'sources', 'missing', 'issues'] + [f'{LABEL[s]} last seen' for s in SOURCES]
        with open(CSVOUT, 'w', newline='', encoding='utf-8-sig') as f:
            w = csv.writer(f); w.writerow(cols)
            for d in sorted(shown, key=lambda d: (d['class'] != 'laptop', d['host'])):
                w.writerow([d['host'], d['serial'], d['class'], d['class_reason'], d['status'], ymd(d['last_seen']), d['vendor'] or d['manufacturer'], d['model'],
                            d['os'], d['user'], d['display_name'], d['assigned'], d['department'], d['location'], d['location_source'], d['country'], d['ip'],
                            d['fs_tag'], d['fs_state'], ymd(d['purchased']), round(d['age_days'] / 365.25, 1) if d['age_days'] else '', d['age_source'],
                            ymd(d['replace_due']), ymd(d['warranty_end']), ' '.join(LABEL[s] for s in SOURCES if d['in'][s]), ', '.join(d['missing']),
                            '; '.join(d['issues'])] + [ymd(d['seen'][s]) if d['in'][s] else '' for s in SOURCES])
        log('wrote', CSVOUT, len(shown), 'rows')

    seen_k, body = set(), []
    for line in OUT:
        k = line.rsplit(' ', 1)[0]
        if k not in seen_k: seen_k.add(k); body.append(line)
    summary = f"{len(laptops)} laptops ({len(act)} active), {len(devices)} devices from {len(records)} records; sections {SEC}"
    if DEBUG:
        print('\n'.join(l for l in body if not l.startswith('laptop_device_')))
        print('\n'.join([l for l in body if l.startswith('laptop_device_last_seen')][:5]))
        log(len(body), 'series;', summary); return
    data = ('\n'.join(body) + '\n').encode()
    st, r = http(f'{PG}/metrics/job/laptops', data=data, method='PUT' if up else 'POST', headers={'Content-Type': 'text/plain'}, retries=2)
    if st in (200, 202): log('pushed', len(body), 'series;', summary)
    else: log('ERROR push failed:', st, str(r)[:300]); sys.exit(1)


if __name__ == '__main__':
    main()

#!/usr/bin/env python3
"""HQ FortiGate + FortiLink-managed FortiSwitches -> Pushgateway (job="fortigate"). Read-only REST API key.
Env (file /creds/fortigate.env, Secret fortigate-collector-creds): FG_URL=https://<mgmt address>  FG_TOKEN=<REST API key>
   python3 fortigate-metrics.py --debug   print the metrics instead of pushing
Covers: FortiGate CPU/memory/sessions, HA pair + config sync, interfaces/VLANs (state, speed, traffic, errors), routing table,
IPsec tunnels, and per switch: online, firmware, end-of-support, health (CPU, memory, temperature, fans, PSUs, PoE),
ports (up/down, speed, VLAN, uplinks, traffic, errors, drops) and optics; FortiAPs (online, clients, radios, the switch port each is on).
   python3 fortigate-metrics.py --debug --ap-fields   also print the raw FortiAP fields (to check names on new firmware)"""
import json, os, ssl, sys, time, urllib.request, urllib.error, urllib.parse
ENVF = os.environ.get('ENVF', '/creds/fortigate.env')
if os.path.exists(ENVF):
    for line in open(ENVF):
        line = line.strip().replace('\r', '')
        if '=' in line and not line.startswith('#'):
            k, v = line.split('=', 1); os.environ.setdefault(k.strip(), v.strip().strip('"'))
# Sites: FG_URL/FG_TOKEN = HQ (site name FG_SITE, default HQ); any FG_<NAME>_URL + FG_<NAME>_TOKEN adds site <Name> (e.g. FG_SILWOOD_URL)
SITES = []
if os.environ.get('FG_URL'): SITES.append((os.environ.get('FG_SITE', 'HQ'), os.environ['FG_URL'].rstrip('/'), os.environ['FG_TOKEN']))
for k in sorted(os.environ):
    if k.startswith('FG_') and k.endswith('_URL') and k != 'FG_URL':
        n = k[3:-4]; t = os.environ.get(f'FG_{n}_TOKEN')
        if t: SITES.append((n.replace('_', ' ').title().replace(' ', '-'), os.environ[k].rstrip('/'), t))
if not SITES: raise SystemExit('No FortiGate configured (FG_URL / FG_TOKEN)')
PG = os.environ.get('PUSHGATEWAY_URL', 'http://pushgateway.monitoring.svc:9091'); DEBUG = '--debug' in sys.argv
CTX = ssl.create_default_context(); CTX.check_hostname = False; CTX.verify_mode = ssl.CERT_NONE   # FortiGate self-signed admin cert
class Locked(Exception): pass
def log(*a): print(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), *a, file=sys.stderr)
def get(path):
    req = urllib.request.Request(f'{URL}/api/v2/{path}', headers={'Authorization': f'Bearer {TOKEN}', 'Accept': 'application/json'})
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=30) as r: return json.load(r)
    except urllib.error.HTTPError as e:
        ERR.append(f'{path}: HTTP {e.code}'); log('WARN', SITE, path, 'HTTP', e.code)
        if e.code in (401, 429): raise Locked()   # stop calling this FortiGate so it doesn't lock the address out
    except Exception as e:
        ERR.append(f'{path}: {e}'); log('WARN', SITE, path, e)
    return None
def esc(v): return str(v if v is not None else '').replace('\\', '\\\\').replace('"', '\\"').replace('\n', ' ')
def m(name, labels, value):
    if value is None: return
    try: value = float(value)
    except (TypeError, ValueError): return
    value = int(value) if value.is_integer() else round(value, 3)   # keep full precision for byte counters
    lab = ','.join(f'{k}="{esc(v)}"' for k, v in {'site': SITE, **labels}.items())
    OUT.append(f'fortigate_{name}{{{lab}}} {value}')
def push(fail=False):
    up = 0 if fail or not OUT else 1
    m('up', {}, up); m('collector_last_run_timestamp', {}, int(time.time()))
    seen, body = set(), []
    for l in OUT:
        k = l.rsplit(' ', 1)[0]
        if k not in seen: seen.add(k); body.append(l)
    data = ('\n'.join(body) + '\n').encode()
    if DEBUG: print(data.decode()); log(SITE, len(body), 'series;', 'errors:', ERR or 'none'); return 0
    # up=1: replace this site's group; up=0: only update up/last-run so the last good data stays visible
    req = urllib.request.Request(f'{PG}/metrics/job/fortigate/site/{urllib.parse.quote(SITE)}', data=data, method='PUT' if up else 'POST')
    try: urllib.request.urlopen(req, timeout=30); log(SITE, 'pushed', len(body), 'series; errors:', ERR or 'none')
    except Exception as e: log('ERROR push failed:', e); return 1
    return 0

def collect():
    # ---- FortiGate
    st = get('monitor/system/status') or {}
    if not st: raise Locked()   # unreachable / refused - skip this site rather than wait for every call to time out
    r = st.get('results') or {}
    m('info', {'hostname': r.get('hostname', ''), 'model': f"{r.get('model_name','')} {r.get('model_number','')}".strip(),
               'version': st.get('version', ''), 'build': st.get('build', ''), 'serial': st.get('serial', '')}, 1)
    ru = (get('monitor/system/resource/usage?interval=1-min') or {}).get('results') or {}
    for key, name in [('cpu', 'cpu_percent'), ('mem', 'memory_percent'), ('disk', 'disk_percent'), ('session', 'sessions'),
                      ('setuprate', 'session_setup_rate'), ('npu_session', 'npu_sessions')]:
        v = ru.get(key)
        if isinstance(v, list) and v and isinstance(v[0], dict): m(name, {}, v[0].get('current'))
    # HA
    peers = (get('monitor/system/ha-peer') or {}).get('results') or []
    m('ha_members', {}, len(peers))
    for p in peers:
        m('ha_member', {'hostname': p.get('hostname', ''), 'serial': p.get('serial_no', ''),
                        'role': 'primary' if (p.get('primary') or p.get('master')) else 'secondary'}, p.get('priority', 0))
    chk = (get('monitor/system/ha-checksums') or {}).get('results') or []
    if len(chk) > 1:
        alls = {json.dumps((c.get('checksum') or {}).get('all')) for c in chk}
        m('ha_in_sync', {}, 1 if len(alls) == 1 else 0)
    elif peers: m('ha_in_sync', {}, 1 if len(peers) == 1 else 0)
    # interfaces (skip the wireless-controller 'wqtn.*' internals)
    ifs = (get('monitor/system/interface?include_vlan=true&include_aggregate=true') or {}).get('results') or {}
    for name, i in ifs.items():
        if name.startswith('wqtn.'): continue
        L = {'interface': name, 'alias': (i.get('alias') or '').strip('()'), 'ip': i.get('ip', '')}
        m('interface_up', L, 1 if i.get('link') else 0)
        L = {'interface': name}
        m('interface_speed_mbps', L, i.get('speed', 0))
        for k in ('rx_bytes', 'tx_bytes', 'rx_errors', 'tx_errors', 'rx_packets', 'tx_packets'): m(f'interface_{k}_total', L, i.get(k))
    # routing
    routes = (get('monitor/router/ipv4') or {}).get('results')
    if isinstance(routes, list):
        by = {}
        for rt in routes: by[rt.get('type', 'other')] = by.get(rt.get('type', 'other'), 0) + 1
        for t, n in by.items(): m('routes', {'type': t}, n)
        dr = [rt for rt in routes if rt.get('ip_mask') == '0.0.0.0/0']
        m('default_routes', {}, len(dr))
        for rt in dr: m('default_route', {'gateway': rt.get('gateway', ''), 'interface': rt.get('interface', '')}, rt.get('distance', 0))
    # IPsec: site-to-site tunnels individually; dial-up (remote user) tunnels only as a count
    ips = (get('monitor/vpn/ipsec') or {}).get('results')
    if isinstance(ips, list):
        dial = {}
        for t in ips:
            p2 = t.get('proxyid') or []
            if t.get('type') == 'dialup':
                g = p2[0].get('p2name', t.get('name')) if p2 else t.get('name'); dial[g] = dial.get(g, 0) + 1; continue
            if not t.get('type'): continue   # dial-up templates
            L = {'tunnel': t.get('name', ''), 'remote': t.get('rgwy', '')}
            m('ipsec_tunnel_up', L, 1 if any(x.get('status') == 'up' for x in p2) else 0)
            L = {'tunnel': t.get('name', '')}
            m('ipsec_rx_bytes_total', L, t.get('incoming_bytes')); m('ipsec_tx_bytes_total', L, t.get('outgoing_bytes'))
        for g, n in dial.items(): m('ipsec_dialup_connected', {'tunnel': g}, n)

    # ---- FortiSwitches (FortiLink)
    def sw(name, labels, value):   # switch metrics share the fortigate_ prefix -> fortigate_switch_*
        m('switch_' + name, labels, value)
    sws = (get('monitor/switch-controller/managed-switch/status') or {}).get('results') or []
    for s in sws:
        sid = s.get('switch-id', ''); osv = s.get('os_version', '')
        model, _, fw = osv.partition('-')
        sw('up', {'switch': sid, 'serial': s.get('serial', ''), 'ip': s.get('connecting_from', ''), 'model': model,
                  'firmware': fw.split(' ')[0].split(',')[0], 'state': s.get('state', '')}, 1 if s.get('status') == 'Connected' else 0)
        if s.get('eos_date'): sw('end_of_support_timestamp', {'switch': sid}, s['eos_date'])
        for p in s.get('ports') or []:
            port = p.get('interface', '')
            if p.get('fortilink_port') or p.get('fgt_peer_device_name'): role, peer = 'fortilink', p.get('fgt_peer_device_name', '')
            elif p.get('mclag_icl'): role, peer = 'mclag-icl', p.get('isl_peer_device_name', '')
            elif p.get('isl_peer_device_name'): role, peer = 'uplink', p.get('isl_peer_device_name', '')
            else: role, peer = 'access', ''
            sw('port_up', {'switch': sid, 'port': port, 'vlan': p.get('vlan', ''), 'role': role, 'peer': peer}, 1 if p.get('status') == 'up' else 0)
            sw('port_speed_mbps', {'switch': sid, 'port': port}, p.get('speed', 0))
            if p.get('poe_capable'): sw('port_poe_watts', {'switch': sid, 'port': port}, p.get('port_power', 0))
    ps = (get('monitor/switch-controller/managed-switch/port-stats') or {}).get('results') or []
    for s in ps:
        sid = s.get('switch-id', '')
        for port, c in (s.get('ports') or {}).items():
            if not port.startswith('port') or not isinstance(c, dict): continue
            L = {'switch': sid, 'port': port}
            for k in ('rx-bytes', 'tx-bytes', 'rx-errors', 'tx-errors', 'rx-drops', 'tx-drops', 'crc-alignments'):
                sw(f"port_{k.replace('-', '_')}_total", L, c.get(k))
    hs = (get('monitor/switch-controller/managed-switch/health-status') or {}).get('results') or []
    for s in hs:
        sid = s.get('switch-id', ''); su = s.get('summary') or {}; L = {'switch': sid}
        sw('health_ok', L, 1 if su.get('overall') == 'good' else 0)
        for k, name in (('cpu', 'cpu_percent'), ('memory', 'memory_percent'), ('temperature', 'temperature_celsius'), ('uptime', 'uptime_seconds')):
            if isinstance(su.get(k), dict): sw(name, L, su[k].get('value'))
        for k in ('cpu', 'memory', 'temperature'):
            if isinstance(su.get(k), dict): sw('component_ok', {'switch': sid, 'component': k}, 1 if su[k].get('rating') == 'good' else 0)
        for f in s.get('fan') or []: sw('fan_ok', {'switch': sid, 'fan': f.get('module', '')}, 1 if str(f.get('status', '')).lower() in ('good', 'ok') else 0)
        for p in s.get('psu') or []: sw('psu_ok', {'switch': sid, 'psu': p.get('name', '')}, 1 if str(p.get('status', '')).lower() in ('ok', 'good') else 0)
        poe = s.get('poe') or {}
        if poe.get('max_value'): sw('poe_watts', L, poe.get('value')); sw('poe_max_watts', L, poe.get('max_value'))
    xs = (get('monitor/switch-controller/managed-switch/transceivers') or {}).get('results') or []
    for x in xs:
        sw('transceiver_ok', {'switch': x.get('fortiswitch_id', ''), 'port': x.get('port', ''), 'type': x.get('type', ''),
                              'part': x.get('vendor_part_number', '')}, 1 if x.get('status') == 'ok' else 0)

    # ---- FortiAPs (WiFi & Switch Controller) - needs read access to "wifi" in the REST API admin profile
    aps = (get('monitor/wifi/managed_ap') or {}).get('results') or []
    if '--ap-fields' in sys.argv and aps:
        log(SITE, 'managed_ap fields:', sorted(aps[0].keys())); log(SITE, 'first AP:', json.dumps(aps[0])[:1500])
    # which switch port each AP is on: LLDP seen by the AP first, then the switches' detected-device (MAC) table
    det = {}
    for d in (get('monitor/switch-controller/detected-device') or {}).get('results') or []:
        if d.get('mac'): det[d['mac'].lower()] = (d.get('switch_id', ''), d.get('port_name', ''))
    for a in aps:
        name = a.get('name') or a.get('wtp_id') or a.get('serial', '')
        sw_, port = '', ''
        for l in a.get('lldp') or []:
            if l.get('system_name'): sw_, port = l.get('system_name', ''), l.get('port_id', '') or l.get('port_description', ''); break
        if not sw_:
            for k in ('board_mac', 'mac', 'base_mac', 'wtp_mac'):
                if a.get(k) and a[k].lower() in det: sw_, port = det[a[k].lower()]; break
        model = (a.get('os_version') or '').split('-')[0] or a.get('wtp_profile', '')
        status = str(a.get('status') or a.get('state') or '').lower()
        m('ap_up', {'ap': name, 'serial': a.get('serial', ''), 'model': model, 'ip': a.get('connecting_from', '') or a.get('local_ipv4_addr', ''),
                    'switch': sw_, 'port': port, 'status': status}, 1 if status in ('connected', 'online', 'run') else 0)
        m('ap_clients', {'ap': name}, a.get('clients', a.get('client_count')))
        for r in a.get('radio') or []:
            R = {'ap': name, 'radio': str(r.get('radio_id', '')), 'band': r.get('band', '') or r.get('radio_type', '')}
            m('ap_radio_clients', R, r.get('client_count'))
            m('ap_radio_channel', R, r.get('oper_chan'))
            m('ap_radio_utilization_percent', R, r.get('channel_utilization_percent', r.get('channel_utilization')))

    return push()

rc = 0
if not DEBUG:   # old single-site group from before sites were added (job=fortigate only) - remove it
    try: urllib.request.urlopen(urllib.request.Request(f'{PG}/metrics/job/fortigate', method='DELETE'), timeout=15)
    except Exception: pass
for SITE, URL, TOKEN in SITES:
    OUT, ERR = [], []
    try: rc |= collect()
    except Locked: OUT = []; rc |= push(fail=True)
sys.exit(rc)

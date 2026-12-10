#!/usr/bin/env python3
"""Libraesva Email Security Gateway (cabi.esvacloud.com) -> Pushgateway (job="esg"). Read-only.
Logs in as an API User (POST /api/v2/login, password = its API key) and acts as ESG_SWITCH_USER (X-Switch-User).
Uses the built-in saved searches 'Last hour' and 'Last 24 hours' for the reports.
Env file (/creds/esg.env, Secret esg-collector-creds): ESG_URL, ESG_USER, ESG_KEY, ESG_SWITCH_USER.
   python3 esg-metrics.py --debug   print instead of pushing.   Runs every 15 minutes (CronJob monitoring/esg-collector)."""
import json, os, re, sys, time, urllib.request, urllib.error, urllib.parse
from datetime import datetime
CRED = os.environ.get('ENVF', '/creds/esg.env'); DEBUG = '--debug' in sys.argv
PG = os.environ.get('PUSHGATEWAY_URL', 'http://pushgateway.monitoring.svc:9091')
E = {}
for l in open(CRED):
    l = l.strip().replace('\r', '')
    if '=' in l and not l.startswith('#'): k, v = l.split('=', 1); E[k.strip()] = v.strip().strip('"').strip("'")
U = E['ESG_URL'].rstrip('/') + '/api/v2'
OUT, SEC = [], {}
def log(*a): print(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), *a, file=sys.stderr)
def esc(v): return str(v if v is not None else '').replace('\\', '\\\\').replace('"', '\\"').replace('\n', ' ')[:150]
def m(name, labels, value):
    try: value = float(value)
    except (TypeError, ValueError): return
    value = int(value) if value.is_integer() else round(value, 3)
    lab = ','.join(f'{k}="{esc(v)}"' for k, v in labels.items())
    OUT.append(f'esg_{name}{{{lab}}} {value}' if lab else f'esg_{name} {value}')
def call(path, body=None):
    h = {'Accept': 'application/json', 'Content-Type': 'application/json'}
    if TOK: h.update({'X-ESG-Auth-Token': TOK, 'X-Switch-User': E.get('ESG_SWITCH_USER', '')})
    req = urllib.request.Request(U + path, data=json.dumps(body).encode() if body is not None else None, headers=h, method='POST' if body is not None else 'GET')
    with urllib.request.urlopen(req, timeout=120) as r: return json.load(r)
TOK = None
def ts(s):
    try: return datetime.fromisoformat(str(s).replace('Z', '+00:00')).timestamp()
    except Exception: return 0
def category(rid, name):
    n = (name or '').lower()
    if re.search(r'virus|malware|infect|phish|quicksand|urlsand|sandbox|whaling|bec|impersonat|dangerous|threat|ransom', n): return 'Threat'
    if 'spam' in n or 'bulk' in n or 'blocklist' in n or 'blacklist' in n: return 'Spam'
    if rid is not None and int(rid) >= 100: return 'Rejected at gateway'
    if re.search(r'dlp|policy|attachment|file', n): return 'Policy'
    return 'Delivered'
try:
    TOK = call('/login', {'username': E['ESG_USER'], 'password': E.get('ESG_KEY') or E.get('ESG_PASS')}).get('token')
except Exception as x: log('ERROR login:', x)
if TOK:
    # saved search ids by name
    try: ss = {s['name']: s['id'] for s in call('/saved-search?itemsPerPage=100')}
    except Exception as x: ss = {}; log('WARN saved searches:', x)
    s24, s1 = ss.get('Last 24 hours'), ss.get('Last hour')
    # mail results summary (24h and last hour)
    for sid, win in ((s24, '24h'), (s1, '1h')):
        if not sid: SEC[f'summary_{win}'] = 0; continue
        try:
            rows = call(f'/report/summary?search={sid}').get('summary', {}).get('rows', [])
            agg = {}
            for r in rows:
                res = r.get('result') or {}; k = (res.get('id'), res.get('name'))
                a = agg.setdefault(k, [0, 0]); a[0] += r.get('incoming') or 0; a[1] += r.get('outgoing') or 0
            for (rid, name), (i, o) in agg.items():
                cat = category(rid, name)
                m(f'messages_{win}', {'result': name, 'result_id': rid, 'category': cat, 'direction': 'incoming'}, i)
                m(f'messages_{win}', {'result': name, 'result_id': rid, 'category': cat, 'direction': 'outgoing'}, o)
            SEC[f'summary_{win}'] = 1
        except Exception as x: log('WARN summary', win, x); SEC[f'summary_{win}'] = 0
    # mail server flow (per 10 minutes over the last 24h): latest values + 24h totals
    try:
        rep = call(f'/report/mta-statistics?search={s24}')
        for sec, d in rep.items():
            rows = d.get('rows') or []
            if not rows: continue
            last = max(rows, key=lambda r: r.get('timestamp', 0))
            for k in ('received', 'sent', 'bounced', 'rejected', 'deferred', 'queued'):
                if k in last:
                    m('mta_rate', {'measure': k, 'report': sec}, last[k])
                    m('mta_24h_avg', {'measure': k, 'report': sec}, sum(r.get(k) or 0 for r in rows) / len(rows))
        SEC['mta'] = 1
    except Exception as x: log('WARN mta-statistics:', x); SEC['mta'] = 0
    # top-N reports (24h), generic: item = text columns, measure = numeric columns
    for rep in ('most-targeted-recipients', 'top-sender-domains-by-quantity', 'top-mail-relays', 'spam-rules-hits', 'ai-classifier-statistics'):
        try:
            data = call(f'/report/{rep}?search={s24}')
            for sec, d in data.items():
                if not isinstance(d, dict): continue
                for r in (d.get('rows') or [])[:25]:
                    item = ' / '.join(str(v.get('name') if isinstance(v, dict) else v) for k, v in r.items() if not isinstance(v, (int, float)) and k not in ('date', 'timestamp'))
                    for k, v in r.items():
                        if isinstance(v, (int, float)) and k not in ('timestamp',): m('report_value', {'report': rep, 'section': sec, 'item': item, 'measure': k}, v)
            SEC[rep] = 1
        except Exception as x: log('WARN report', rep, x); SEC[rep] = 0
    # recent threats (24h)
    try:
        rows = call('/message?date_range=last_24_hours&type=threats&itemsPerPage=50') or []
        for r in rows:
            rc = r.get('recipients'); rc = rc[0] if isinstance(rc, list) and rc else rc
            rc = rc.get('email') if isinstance(rc, dict) else rc
            m('recent_threat', {'result': (r.get('result') or {}).get('name', ''), 'sender': r.get('sender') or r.get('headerFrom') or '', 'sender_ip': r.get('senderIp') or '',
                                'recipient': rc or '', 'subject': (r.get('subject') or '')[:100], 'quarantined': 'yes' if r.get('quarantined') else 'no'}, ts(r.get('receivedOn')))
        m('threats_listed_24h', {}, len(rows)); SEC['threats'] = 1
    except Exception as x: log('WARN threats:', x); SEC['threats'] = 0
    # quarantine release requests waiting, licence, version
    try: m('release_requests', {}, len(call('/quarantine/release-request-entry?itemsPerPage=150') or [])); SEC['release_requests'] = 1
    except Exception as x: log('WARN release requests:', x); SEC['release_requests'] = 0
    try:
        lic = call('/licensing/license'); lic = lic[0] if isinstance(lic, list) and lic else lic
        m('license_expiry_timestamp', {}, ts(lic.get('expires'))); m('license_seats', {}, lic.get('licensedCount'))
        for k, v in lic.items():
            if k.endswith('Enabled') and isinstance(v, bool): m('feature_enabled', {'feature': k[:-7]}, 1 if v else 0)
        SEC['license'] = 1
    except Exception as x: log('WARN licence:', x); SEC['license'] = 0
    try: v = call('/version'); m('version_info', {'name': v.get('name', ''), 'version': v.get('version', '')}, 1)
    except Exception: pass
for s, v in SEC.items(): m('section_ok', {'section': s}, v)
up = 1 if TOK and any(SEC.values()) else 0
m('up', {}, up); m('collector_last_run_timestamp', {}, int(time.time()))
seen, body = set(), []
for l in OUT:
    k = l.rsplit(' ', 1)[0]
    if k not in seen: seen.add(k); body.append(l)
data = ('\n'.join(body) + '\n').encode()
if DEBUG: print(data.decode()); log(len(body), 'series; sections', SEC); sys.exit(0)
try:
    urllib.request.urlopen(urllib.request.Request(f'{PG}/metrics/job/esg', data=data, method='PUT' if up else 'POST'), timeout=30)
    log('pushed', len(body), 'series; sections', SEC)
except Exception as x: log('ERROR push failed:', x); sys.exit(1)

#!/usr/bin/env python3
"""NIST CSF 2.0 manual attestations -> Pushgateway (job="nist") for the NIST CSF tab of the SOC hub.
Reads /config/nist-attestations.csv (ConfigMap nist-attestations). No credentials, nothing external.
Columns: id, function, item, owner, status, last_reviewed (YYYY-MM-DD), review_every_days, evidence
status: met | partial | not_met | not_assessed | n/a
Metrics:
  nist_attestation_info{id,function,item,owner,state,last_reviewed,due,evidence} 1   (state adds "review overdue")
  nist_attestation_score{id,function,item}            met 1, partial 0.5, not met / overdue 0  (not pushed for not assessed / n/a)
  nist_attestation_overdue{id,function,item,owner}    1 when an assessed item is past its review date
  nist_attestation_review_due_timestamp{id,function,item}
  nist_attestations{state}                             counts
   python3 nist-metrics.py --debug     print instead of pushing.  Runs hourly (CronJob monitoring/nist-collector)."""
import csv, os, sys, time, urllib.request
from datetime import datetime, timezone

CSV = os.environ.get('NIST_CSV', '/config/nist-attestations.csv')
PG = os.environ.get('PUSHGATEWAY_URL', 'http://pushgateway.monitoring.svc:9091')
DEBUG = '--debug' in sys.argv
NOW = time.time(); OUT = []
FUNCS = {'GV', 'ID', 'PR', 'DE', 'RS', 'RC'}
SCORE = {'met': 1, 'partial': 0.5, 'not_met': 0}


def log(*a): print(time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), *a, file=sys.stderr)
def esc(v): return str(v if v is not None else '').replace('\\', '\\\\').replace('"', '\\"').replace('\n', ' ').replace('\r', ' ')[:200]


def m(name, labels, value):
    lab = ','.join(f'{k}="{esc(v)}"' for k, v in labels.items())
    OUT.append(f'nist_{name}{{{lab}}} {value}' if lab else f'nist_{name} {value}')


def day(s):
    try: return datetime.strptime(s.strip(), '%Y-%m-%d').replace(tzinfo=timezone.utc).timestamp()
    except (ValueError, AttributeError): return None


up, counts, seen = 0, {}, set()
try:
    with open(CSV, newline='', encoding='utf-8-sig') as f:
        rows = [r for r in csv.DictReader(f) if (r.get('id') or '').strip() and not r['id'].lstrip().startswith('#')]
    for r in rows:
        r = {k.strip(): (v or '').strip() for k, v in r.items() if k}
        cid, fn = r['id'], r.get('function', '').upper() or r['id'][:2].upper()
        if fn not in FUNCS: log('WARN', cid, 'has unknown function', fn); continue
        key = (cid, r.get('item', ''))
        if key in seen: log('WARN duplicate', cid, r.get('item')); continue
        seen.add(key)
        st = (r.get('status') or 'not_assessed').lower().replace(' ', '_').replace('-', '_')
        if st in ('na', 'n/a', 'not_applicable'): st = 'n/a'
        if st not in SCORE and st not in ('not_assessed', 'n/a'): log('WARN', cid, 'unknown status', st, '- treated as not_assessed'); st = 'not_assessed'
        last = day(r.get('last_reviewed', ''))
        try: every = int(r.get('review_every_days') or 365)
        except ValueError: every = 365
        due = last + every * 86400 if last else None
        overdue = st in SCORE and (due is None or due < NOW)            # an assessed item with no review date counts as overdue
        state = 'review overdue' if overdue else st.replace('_', ' ')
        base = {'id': cid, 'function': fn, 'item': r.get('item', '')}
        m('attestation_info', {**base, 'owner': r.get('owner', ''), 'state': state, 'last_reviewed': r.get('last_reviewed', '') or '-',
                                'due': datetime.fromtimestamp(due, timezone.utc).strftime('%Y-%m-%d') if due else '-',
                                'evidence': r.get('evidence', '')}, 1)
        if st in SCORE:
            m('attestation_score', base, 0 if overdue else SCORE[st])
            m('attestation_overdue', {**base, 'owner': r.get('owner', '')}, 1 if overdue else 0)
        if due: m('attestation_review_due_timestamp', base, int(due))
        counts[state] = counts.get(state, 0) + 1
    for s in ('met', 'partial', 'not met', 'review overdue', 'not assessed', 'n/a'):
        m('attestations', {'state': s}, counts.get(s, 0))
    up = 1
except Exception as x:
    log('ERROR reading', CSV, x)
m('up', {}, up); m('collector_last_run_timestamp', {}, int(time.time()))
data = ('\n'.join(OUT) + '\n').encode()
if DEBUG: print(data.decode()); log(len(OUT), 'series', counts); sys.exit(0)
try:
    urllib.request.urlopen(urllib.request.Request(f'{PG}/metrics/job/nist', data=data, method='PUT' if up else 'POST'), timeout=30)
    log('pushed', len(OUT), 'series', counts)
except Exception as x: log('ERROR push failed:', x); sys.exit(1)

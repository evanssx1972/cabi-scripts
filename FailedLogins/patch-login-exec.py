#!/usr/bin/env python3
"""Adds the EXECUTIVE TEAM watch to the failed-logins collector (job="logins").
For each exec account it pushes, from the Entra ID sign-in log it already reads (interrupts excluded):
  login_exec_failures_24h / _15m{user,name}        failed sign-ins (always pushed, 0 = clean, so every exec shows on the board)
  login_exec_risky_24h / _15m{user,name}           MFA failed, blocked by Conditional Access / security defaults, locked out / malicious IP
  login_exec_ips_24h, login_exec_countries_24h     how many different source IPs / countries the failures came from
  login_exec_last_failure_timestamp{user,name}
  login_exec_failures_by_reason_24h{user,name,category}
  login_exec_recent_failure{user,name,category,app,ip,country,reason} = time   (newest 10 per exec)
Usage:  python3 patch-login-exec.py [path]   (default ~/logins/login-metrics.py; dry run unless --apply, which keeps a backup)
Change the list: edit EXEC_TEAM in login-metrics.py after patching, then ./install-login-collector.sh --update"""
import os, shutil, sys, time
p = next((a for a in sys.argv[1:] if not a.startswith('--')), os.path.expanduser('~/logins/login-metrics.py'))
s = open(p).read()
if 'def exec_team(' in s: sys.exit('Already patched: ' + p)
anchor = "    for r in sorted(real, key=lambda r: -r['_t'])[:60]:"
if s.count(anchor) != 1 or 'def entra():' not in s: sys.exit('Could not find the Entra section in ' + p + ' - nothing changed (send me the file)')
block = '''# ------------------------------------------------------------------ Executive team (highlighted on Failed logins + SOC, emailed to the SOC team)
EXEC_TEAM = {'a.robinson@cabi.org': 'Andy Robinson', 'c.mcnamara@cabi.org': 'Caroline McNamara', 'd.elger@cabi.org': 'Daniel Elger',
             'd.croft@cabi.org': 'Debbie Croft', 'g.pitts@cabi.org': 'Gary Pitts', 'l.kimutai@cabi.org': 'Leonard Kimutai',
             'l.copsey@cabi.org': 'Linda Copsey', 'p.ombonyo@cabi.org': 'Phyllis Engefu Ombonyo', 's.brannan@cabi.org': 'Samantha Brannan',
             's.holmes@cabi.org': 'Sarah Holmes', 'u.kuhlmann@cabi.org': 'Ulrich Kuhlmann'}
EXEC_RISKY = ('MFA failed', 'Locked out / malicious IP blocked', 'Blocked by Conditional Access', 'Blocked by security defaults',
              'External security challenge failed')
def exec_team(rows):
    by = {}
    for r in rows:
        u = (r.get('userPrincipalName') or '').strip().lower()
        if u in EXEC_TEAM and not r['_int']: by.setdefault(u, []).append(r)
    for u, name in EXEC_TEAM.items():
        rs = by.get(u, []); lab = {'user': u, 'name': name}; new = [r for r in rs if r['_t'] > NOW - 900]
        m('exec_failures_24h', lab, len(rs)); m('exec_failures_15m', lab, len(new))
        m('exec_risky_24h', lab, sum(1 for r in rs if r['_cat'] in EXEC_RISKY)); m('exec_risky_15m', lab, sum(1 for r in new if r['_cat'] in EXEC_RISKY))
        m('exec_ips_24h', lab, len({r.get('ipAddress') or '?' for r in rs})); m('exec_countries_24h', lab, len({r['_cc'] for r in rs}))
        if not rs: continue
        m('exec_last_failure_timestamp', lab, max(r['_t'] for r in rs))
        cats = {}
        for r in rs: cats[r['_cat']] = cats.get(r['_cat'], 0) + 1
        for c, n in cats.items(): m('exec_failures_by_reason_24h', {**lab, 'category': c}, n)
        for r in sorted(rs, key=lambda r: -r['_t'])[:10]:
            m('exec_recent_failure', {**lab, 'category': r['_cat'], 'app': r.get('appDisplayName') or '', 'ip': r.get('ipAddress') or '',
                                      'country': r['_cc'], 'reason': (r.get('status') or {}).get('failureReason') or ''}, r['_t'])
    log('exec team:', sum(len(v) for v in by.values()), 'failed sign-ins in 24h across', len(by), 'of', len(EXEC_TEAM), 'accounts')
'''
s = s.replace('def entra():', block + 'def entra():', 1).replace(anchor, '    exec_team(rows)\n' + anchor, 1)
compile(s, p, 'exec')
if '--apply' not in sys.argv: print('Dry run OK - run again with --apply to change', p); sys.exit()
b = p + '.bak-' + time.strftime('%Y%m%d-%H%M'); shutil.copy2(p, b); open(p, 'w').write(s)
print('Patched', p, '(backup', b + ')')

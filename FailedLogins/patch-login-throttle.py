#!/usr/bin/env python3
"""Makes the login collector ride out Microsoft Graph throttling (HTTP 429) on the Entra sign-in log query:
waits for Retry-After (max 60 s) and retries up to 4 times instead of giving up - which made the SOC/Failed logins tiles show
'Not connected' for that run.   python3 patch-login-throttle.py [path]   (default ~/logins/login-metrics.py; dry run unless --apply)"""
import os, shutil, sys, time
p = next((a for a in sys.argv[1:] if not a.startswith('--')), os.path.expanduser('~/logins/login-metrics.py'))
s = open(p).read()
if '_graph_get(' in s: sys.exit('Already patched: ' + p)
old = "            r = json.load(urllib.request.urlopen(urllib.request.Request(url, headers={'Authorization': f'Bearer {tok}'}), timeout=120))"
if old not in s: sys.exit('Could not find the sign-in request line in ' + p + ' - nothing changed (send me the file)')
helper = '''def _graph_get(url, tok, tries=5):
    """GET a Graph page; on HTTP 429/503/504 wait for Retry-After (max 60 s) and try again."""
    for i in range(tries):
        try:
            return json.load(urllib.request.urlopen(urllib.request.Request(url, headers={'Authorization': f'Bearer {tok}'}), timeout=120))
        except urllib.error.HTTPError as x:
            if x.code not in (429, 503, 504) or i == tries - 1: raise
            wait = min(int(x.headers.get('Retry-After') or 0) or 10 * (i + 1), 60)
            log(f'Graph HTTP {x.code} (throttled) - waiting {wait}s, retry {i + 1}/{tries - 1}'); time.sleep(wait)
'''
s = s.replace('def entra():', helper + 'def entra():', 1).replace(old, "            r = _graph_get(url, tok)", 1)
compile(s, p, 'exec')
if '--apply' not in sys.argv: print('Dry run OK - run again with --apply to change', p); sys.exit()
b = p + '.bak-' + time.strftime('%Y%m%d-%H%M'); shutil.copy2(p, b); open(p, 'w').write(s)
print('Patched', p, '(backup', b + ')')

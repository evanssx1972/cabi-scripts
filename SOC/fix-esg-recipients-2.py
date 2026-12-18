#!/usr/bin/env python3
"""ESG collector, recipient fix part 2. The gateway's message list DOES have a 'recipients' field, but not in the
shape part 1 expected. This version:
  1. finds any email address anywhere inside 'recipients' (list, object, nested - whatever the shape)
  2. if the list entry has none, asks the gateway for that message's details (GET /message/{id}, max 50 per run)
  3. if still none, logs the SHAPE of 'recipients' (types and key names, no addresses) so we can see it
Run on kubernetes-master-01 as its (after fix-esg-recipients.py):
  python3 fix-esg-recipients-2.py            dry run: diff only
  python3 fix-esg-recipients-2.py --apply    backup to ~/esg-review/, update ConfigMap, run the collector once, show the log
Rollback: kubectl apply -f <backup printed by --apply>"""
import difflib, json, os, re, subprocess, sys, time
APPLY = "--apply" in sys.argv
NAME, KEY = "esg-collector-script", "esg-metrics.py"
def sh(*a, inp=None, ok=False):
    r = subprocess.run(a, input=inp, capture_output=True, text=True)
    if r.returncode and not ok: sys.exit(f"{' '.join(a[:5])} failed: {r.stderr.strip()}")
    return r.stdout
src = json.loads(sh("kubectl", "-n", "monitoring", "get", "configmap", NAME, "-o", "json"))["data"][KEY]
if "def find_at(" in src: print("Already patched (part 2) - nothing to do."); sys.exit(0)
m = re.search(r"^def rcpt\(r\):\n(?:    .*\n)+", src, re.M)
if not m: sys.exit("Part 1 helper rcpt() not found - run fix-esg-recipients.py --apply first. Nothing changed.")
FUNCS = '''def find_at(v, depth=0):
    """First email address anywhere inside v (string, list or object)."""
    if depth > 4 or v is None: return ''
    if isinstance(v, str): return v.strip() if '@' in v else ''
    if isinstance(v, dict):
        for k in ('email', 'address', 'emailAddress', 'recipient', 'rcpt', 'to', 'value', 'name'):
            a = find_at(v.get(k), depth + 1)
            if a: return a
        v = list(v.values())
    if isinstance(v, list):
        for x in v:
            a = find_at(x, depth + 1)
            if a: return a
    return ''
def rcpt(r):
    """First recipient of a Libraesva message, whichever field it is in."""
    for k in ('recipients', 'recipient', 'rcptTo', 'rcpt', 'envelopeTo', 'envelopeRecipients', 'to', 'headerTo'):
        a = find_at(r.get(k))
        if a: return a
    return ''
def shape(v, depth=0):
    """Structure of v with the values hidden - for the log."""
    if depth > 3: return '...'
    if isinstance(v, dict): return {k: shape(x, depth + 1) for k, x in list(v.items())[:12]}
    if isinstance(v, list): return [shape(v[0], depth + 1), f'({len(v)} items)'] if v else []
    return type(v).__name__
DETAIL = {'left': 50}
def rcpt_full(r):
    """rcpt() from the list entry; if empty, from the message's own record (max 50 lookups per run)."""
    a = rcpt(r)
    if a or not r.get('id') or DETAIL['left'] <= 0: return a
    DETAIL['left'] -= 1
    try:
        d = call(f"/message/{r['id']}")
        d = d[0] if isinstance(d, list) and d else d
        return rcpt(d) if isinstance(d, dict) else ''
    except Exception as x:
        if DETAIL['left'] == 49: log('WARN message detail:', x)
        return ''
'''
new = src[:m.start()] + FUNCS + src[m.end():]
OLD1 = "            rc = rcpt(r)\n"
OLD2 = "        if rows and not any(rcpt(r) for r in rows): log('WARN threats: no recipient found; message fields are:', sorted(rows[0].keys()))\n"
NEW1 = "            rc = rcpt_full(r); r['_rc'] = rc\n"
NEW2 = ("        if rows and not any(r.get('_rc') for r in rows): log('WARN threats: no recipient found; recipients field looks like:', "
        "json.dumps(shape(rows[0].get('recipients'))), '| detail lookups used:', 50 - DETAIL['left'])\n")
for o, n in ((OLD1, NEW1), (OLD2, NEW2)):
    if o not in new: sys.exit(f"COULD NOT FIND:\n{o}\nNothing changed.")
    new = new.replace(o, n, 1)
compile(new, KEY, "exec")
sys.stdout.writelines(difflib.unified_diff(src.splitlines(True), new.splitlines(True), KEY, KEY + " (new)"))
if not APPLY: print("\nDRY RUN - nothing changed. Run again with --apply."); sys.exit(0)
d = os.path.expanduser("~/esg-review"); os.makedirs(d, exist_ok=True)
b = f"{d}/{NAME}-before-part2-{time.strftime('%Y%m%d-%H%M')}.yaml"
open(b, "w").write(sh("kubectl", "-n", "monitoring", "get", "configmap", NAME, "-o", "yaml"))
open(f"{d}/esg-metrics.py", "w").write(new)
y = sh("kubectl", "-n", "monitoring", "create", "configmap", NAME, f"--from-file={KEY}={d}/esg-metrics.py", "--dry-run=client", "-o", "yaml")
print(sh("kubectl", "apply", "-f", "-", inp=y).strip()); print(f"backup: {b}\nrollback: kubectl apply -f {b}")
job = f"esg-now-{time.strftime('%H%M%S')}"
print(sh("kubectl", "-n", "monitoring", "create", "job", "--from=cronjob/esg-collector", job).strip())
print("waiting up to 4 minutes...")
sh("kubectl", "-n", "monitoring", "wait", "--for=condition=complete", f"job/{job}", "--timeout=240s", ok=True)
print(sh("kubectl", "-n", "monitoring", "logs", f"job/{job}", "--tail=20", ok=True))

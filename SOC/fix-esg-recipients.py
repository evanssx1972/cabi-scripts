#!/usr/bin/env python3
"""EsgThreatSpike emails show "Targeted: (45)" with no names: the ESG collector stores an empty recipient for every
blocked message. It reads r['recipients'][0]['email'], which Libraesva's /message list doesn't seem to fill.
This patch makes esg-metrics.py try every likely recipient field (recipients, recipient, rcptTo, envelopeTo, to,
headerTo; strings, lists or objects with email/address). If it still finds none, the job log lists the field NAMES
(not values) of one message, so we can see where the recipient lives.
Run on kubernetes-master-01 as its:
  python3 fix-esg-recipients.py            dry run: finds the ConfigMap, shows the diff
  python3 fix-esg-recipients.py --apply    backup to ~/esg-review/, update the ConfigMap, run the collector once, show results
Rollback: kubectl apply -f <backup printed by --apply>"""
import difflib, json, os, subprocess, sys, time
APPLY = "--apply" in sys.argv
def sh(*a, inp=None, ok=False):
    r = subprocess.run(a, input=inp, capture_output=True, text=True)
    if r.returncode and not ok: sys.exit(f"{' '.join(a[:5])} failed: {r.stderr.strip()}")
    return r.stdout
cms = json.loads(sh("kubectl", "-n", "monitoring", "get", "configmaps", "-o", "json"))["items"]
hit = [(c, k) for c in cms for k in (c.get("data") or {}) if k == "esg-metrics.py"]
if len(hit) != 1: sys.exit(f"Expected one ConfigMap with key esg-metrics.py, found {[(c['metadata']['name'], k) for c, k in hit]} - nothing changed")
cm, key = hit[0]; src = cm["data"][key]; name = cm["metadata"]["name"]
print(f"ConfigMap monitoring/{name}, key {key}")
OLD = """            rc = r.get('recipients'); rc = rc[0] if isinstance(rc, list) and rc else rc
            rc = rc.get('email') if isinstance(rc, dict) else rc
"""
NEW = """            rc = rcpt(r)
"""
FUNC = '''def rcpt(r):
    """First recipient of a Libraesva message, whichever field it is in."""
    for k in ('recipients', 'recipient', 'rcptTo', 'rcpt', 'envelopeTo', 'envelopeRecipients', 'to', 'headerTo'):
        v = r.get(k)
        if isinstance(v, list): v = v[0] if v else None
        if isinstance(v, dict): v = v.get('email') or v.get('address') or v.get('recipient') or v.get('rcpt') or v.get('name')
        if v: return str(v).strip()
    return ''
'''
AFTER = """        m('threats_listed_24h', {}, len(rows)); SEC['threats'] = 1
"""
AFTER_NEW = """        if rows and not any(rcpt(r) for r in rows): log('WARN threats: no recipient found; message fields are:', sorted(rows[0].keys()))
        m('threats_listed_24h', {}, len(rows)); SEC['threats'] = 1
"""
new = src
if "def rcpt(r):" in new: print("Already patched - nothing to do."); sys.exit(0)
for o, n in ((OLD, NEW), (AFTER, AFTER_NEW)):
    if o not in new: sys.exit(f"COULD NOT FIND this code in {name}/{key} - nothing changed:\n{o}")
    new = new.replace(o, n, 1)
new = new.replace("TOK = None\n", "TOK = None\n" + FUNC, 1)
if "def rcpt(r):" not in new: sys.exit("Could not place the rcpt() helper - nothing changed")
compile(new, key, "exec")
sys.stdout.writelines(difflib.unified_diff(src.splitlines(True), new.splitlines(True), key, key + " (new)"))
if not APPLY: print("\nDRY RUN - nothing changed. Run again with --apply."); sys.exit(0)
os.makedirs(os.path.expanduser("~/esg-review"), exist_ok=True)
b = os.path.expanduser(f"~/esg-review/{name}-before-{time.strftime('%Y%m%d-%H%M')}.yaml")
open(b, "w").write(sh("kubectl", "-n", "monitoring", "get", "configmap", name, "-o", "yaml"))
open(os.path.expanduser("~/esg-review/esg-metrics.py"), "w").write(new)
y = sh("kubectl", "-n", "monitoring", "create", "configmap", name, f"--from-file={key}=" + os.path.expanduser("~/esg-review/esg-metrics.py"), "--dry-run=client", "-o", "yaml")
print(sh("kubectl", "apply", "-f", "-", inp=y).strip())
print(f"backup: {b}\nrollback: kubectl apply -f {b}")
cj = "esg-collector"; job = f"esg-now-{time.strftime('%H%M%S')}"
if sh("kubectl", "-n", "monitoring", "get", "cronjob", cj, ok=True):
    print(sh("kubectl", "-n", "monitoring", "create", "job", f"--from=cronjob/{cj}", job).strip())
    print("waiting up to 4 minutes for it to finish...")
    sh("kubectl", "-n", "monitoring", "wait", "--for=condition=complete", f"job/{job}", "--timeout=240s", ok=True)
    print(sh("kubectl", "-n", "monitoring", "logs", f"job/{job}", "--tail=20", ok=True))
else:
    print(f"CronJob {cj} not found - the change is picked up at the next scheduled run (every 15 minutes).")

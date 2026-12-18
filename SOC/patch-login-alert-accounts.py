#!/usr/bin/env python3
"""Put the accounts / IPs involved into the failed-login alert emails.
Adds a line at the start of each alert's description, filled in by Prometheus when the alert fires, e.g.
  Accounts: j.bloggs@cabi.org (5x, GB), a.person@cabi.org (2x, US) ...
Alerts changed (whichever exist): FailedLoginEntraLockouts, FailedLoginEntraSpike, FailedLoginPasswordSpray, FailedLoginFirewallAdmin.
Run on kubernetes-master-01 as its:
  python3 patch-login-alert-accounts.py            dry run: shows the new descriptions, server-side validation only
  python3 patch-login-alert-accounts.py --apply    backup to ~/admin-review/, then apply
Rollback: kubectl apply -f <backup file printed by --apply>"""
import json, subprocess, sys, time, os, copy
APPLY = "--apply" in sys.argv
MARK = "{{/* cabi-accounts */}}"
E = 'job=\\"logins\\",source=\\"Entra ID\\"'
def acc(sel, by, fmt, mins=60, n=10):
    q = f'topk({n}, count by ({by}) (login_recent_failure{{{sel}}} > time() - {mins*60}))'
    return f'{MARK}{{{{ range query "{q}" }}}}{fmt}, {{{{ end }}}}'
LINES = {
 "FailedLoginEntraLockouts": "Accounts (last hour): " + acc(f'{E},category=\\"Locked out / malicious IP blocked\\"', "user, country",
                              "{{ .Labels.user }} ({{ .Value }}x, {{ .Labels.country }})"),
 "FailedLoginEntraSpike":    "Most-failing accounts (last hour): " + acc(E, "user", "{{ .Labels.user }} ({{ .Value }}x)"),
 "FailedLoginFirewallAdmin": "Accounts / source (last hour): " + acc('job=\\"logins\\",source=\\"FortiGate\\",category=\\"Firewall admin login\\"',
                              "user, ip", "{{ .Labels.user }} from {{ .Labels.ip }} ({{ .Value }}x)"),
 "FailedLoginPasswordSpray": "Spraying IPs (accounts tried, 24h): " + MARK +
     '{{ range query "topk(5, login_ip_distinct_users_24h{job=\\"logins\\",source=\\"Entra ID\\"} >= 10)" }}'
     '{{ .Labels.ip }} {{ .Labels.country }} ({{ .Value }} accounts), {{ end }}',
}
def sh(*a, inp=None):
    r = subprocess.run(a, input=inp, capture_output=True, text=True)
    if r.returncode: sys.exit(f"{' '.join(a[:4])} failed: {r.stderr.strip()}")
    return r.stdout
rules = json.loads(sh("kubectl", "-n", "monitoring", "get", "prometheusrules", "-o", "json"))["items"]
changed = []
for pr in rules:
    new = copy.deepcopy(pr); hit = False
    for g in new["spec"]["groups"]:
        for r in g["rules"]:
            a = r.get("alert")
            if a not in LINES: continue
            ann = r.setdefault("annotations", {}); d = ann.get("description", "")
            if MARK in d:
                d = d.split("\n", 1)[1] if "\n" in d else ""      # replace our earlier line
            ann["description"] = LINES[a] + "\n" + d
            hit = True
            print(f"== {pr['metadata']['name']} / {g['name']} / {a}\n   new first line: {LINES[a][:220]}...\n")
    if hit: changed.append((pr, new))
if not changed: sys.exit("None of the failed-login alerts found in monitoring PrometheusRules - nothing changed")
for old, new in changed:
    for k in ("resourceVersion", "uid", "creationTimestamp", "generation", "managedFields"): new["metadata"].pop(k, None)
    new["metadata"].get("annotations", {}).pop("kubectl.kubernetes.io/last-applied-configuration", None)
    doc = json.dumps(new)
    print(sh("kubectl", "apply", "--dry-run=server", "-f", "-", inp=doc).strip(), "(server-side validation OK)")
    if APPLY:
        os.makedirs(os.path.expanduser("~/admin-review"), exist_ok=True)
        b = os.path.expanduser(f"~/admin-review/{old['metadata']['name']}-before-accounts-{time.strftime('%Y%m%d-%H%M')}.json")
        o = copy.deepcopy(old)
        for k in ("resourceVersion", "uid", "creationTimestamp", "generation", "managedFields"): o["metadata"].pop(k, None)
        json.dump(o, open(b, "w"), indent=2)
        print(sh("kubectl", "apply", "-f", "-", inp=doc).strip())
        print(f"backup: {b}\nrollback: kubectl apply -f {b}")
if not APPLY: print("\nDRY RUN - nothing applied. Run again with --apply.")

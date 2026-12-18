#!/usr/bin/env python3
"""List the servers in the Server Estate alert emails (instead of just a count).
Adds a first line to each alert's description, filled in by Prometheus when it fires, e.g.
  Servers: HQ-APP01 (HQ), UK-SQL1 (HQ), IO-AB1 (iOmart), ...
Alerts changed: TrendAgentMissingOnServers, WindowsServerUpdatesOverdue (Server Estate data),
                TrendOrFortiClientMissingOnLaptops (Laptop Estate data: hostname, last user, which agent is missing).
Safe to re-run: it replaces its own line, so running it again after an earlier --apply just adds the laptop alert.
Run on kubernetes-master-01 as its:
  python3 patch-estate-alert-lists.py            dry run: shows the new lines + server-side validation only
  python3 patch-estate-alert-lists.py --apply    backup to ~/admin-review/, then apply
Rollback: kubectl apply -f <backup file printed by --apply>"""
import json, subprocess, sys, time, os, copy
APPLY = "--apply" in sys.argv
MARK = "{{/* cabi-list */}}"
def lst(title, sel):
    q = f'max by (hostname, location) (server_device_last_seen_timestamp{{status=\\"Active\\",{sel}}})'
    return f'{title}: {MARK}{{{{ range query "{q}" }}}}{{{{ .Labels.hostname }}}} ({{{{ .Labels.location }}}}), {{{{ end }}}}'
LAPSEL = 'class=\\"laptop\\",status=\\"Active\\"'
LAPQ = (f'topk(60, max by (hostname, user, agent_trend, agent_ems) (laptop_device_last_seen_timestamp{{{LAPSEL},agent_trend=\\"missing\\"}}'
        f' or laptop_device_last_seen_timestamp{{{LAPSEL},agent_ems=\\"missing\\"}}))')
LINES = {
 "TrendAgentMissingOnServers": lst("Servers with no Trend agent", 'agent_trend=\\"missing\\"'),
 "WindowsServerUpdatesOverdue": lst("Servers with updates over 14 days", 'os_state=\\"Updates over 14 days\\"'),
 "TrendOrFortiClientMissingOnLaptops": "Laptops: " + MARK + '{{ range query "' + LAPQ + '" }}{{ .Labels.hostname }} ({{ .Labels.user }}:'
     '{{ if eq .Labels.agent_trend "missing" }} no Trend{{ end }}{{ if eq .Labels.agent_ems "missing" }} no FortiClient{{ end }}), {{ end }}',
}
def sh(*a, inp=None):
    r = subprocess.run(a, input=inp, capture_output=True, text=True)
    if r.returncode: sys.exit(f"{' '.join(a[:4])} failed: {r.stderr.strip()}")
    return r.stdout
# preview what the list will contain now
G = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/"); T = os.environ.get("GRAFANA_TOKEN")
if T:
    import urllib.request, urllib.parse, ssl
    for a, sel in (("TrendAgentMissingOnServers", 'agent_trend="missing"'), ("WindowsServerUpdatesOverdue", 'os_state="Updates over 14 days"')):
        q = f'max by (hostname, location) (server_device_last_seen_timestamp{{status="Active",{sel}}})'
        u = f"{G}/api/datasources/proxy/uid/PBFA97CFB590B2093/api/v1/query?" + urllib.parse.urlencode({"query": q})
        try:
            res = json.load(urllib.request.urlopen(urllib.request.Request(u, headers={"Authorization": f"Bearer {T}"}), context=ssl.create_default_context(), timeout=30))["data"]["result"]
            names = sorted(f"{r['metric'].get('hostname')} ({r['metric'].get('location','')})" for r in res)
            print(f"{a}: {len(names)} server(s) now\n   " + "\n   ".join(names) + "\n")
        except Exception as e: print(f"{a}: preview failed ({e})\n")
    q = LAPQ.replace('\\"', '"')
    u = f"{G}/api/datasources/proxy/uid/PBFA97CFB590B2093/api/v1/query?" + urllib.parse.urlencode({"query": q})
    try:
        res = json.load(urllib.request.urlopen(urllib.request.Request(u, headers={"Authorization": f"Bearer {T}"}), context=ssl.create_default_context(), timeout=30))["data"]["result"]
        rows = sorted(f"{r['metric'].get('hostname')} ({r['metric'].get('user','')}):" + (" no Trend" if r['metric'].get('agent_trend') == 'missing' else '')
                      + (" no FortiClient" if r['metric'].get('agent_ems') == 'missing' else '') for r in res)
        gaps = sum(r.count(" no ") for r in rows)
        print(f"TrendOrFortiClientMissingOnLaptops: {len(rows)} laptop(s), {gaps} gap(s) now\n   " + "\n   ".join(rows) + "\n")
    except Exception as e: print(f"laptops: preview failed ({e})\n")
rules = json.loads(sh("kubectl", "-n", "monitoring", "get", "prometheusrules", "-o", "json"))["items"]
changed = []
for pr in rules:
    new = copy.deepcopy(pr); hit = False
    for g in new["spec"]["groups"]:
        for r in g["rules"]:
            a = r.get("alert")
            if a not in LINES: continue
            ann = r.setdefault("annotations", {}); d = ann.get("description", "")
            if MARK in d: d = d.split("\n", 1)[1] if "\n" in d else ""
            ann["description"] = LINES[a] + "\n" + d
            hit = True; print(f"== {pr['metadata']['name']} / {g['name']} / {a}\n   new first line: {LINES[a][:200]}...\n")
    if hit: changed.append((pr, new))
if not changed: sys.exit("Alerts not found in monitoring PrometheusRules - nothing changed")
STRIP = ("resourceVersion", "uid", "creationTimestamp", "generation", "managedFields")
for old, new in changed:
    for k in STRIP: new["metadata"].pop(k, None)
    new["metadata"].get("annotations", {}).pop("kubectl.kubernetes.io/last-applied-configuration", None)
    doc = json.dumps(new)
    print(sh("kubectl", "apply", "--dry-run=server", "-f", "-", inp=doc).strip(), "(server-side validation OK)")
    if APPLY:
        os.makedirs(os.path.expanduser("~/admin-review"), exist_ok=True)
        b = os.path.expanduser(f"~/admin-review/{old['metadata']['name']}-before-lists-{time.strftime('%Y%m%d-%H%M')}.json")
        o = copy.deepcopy(old)
        for k in STRIP: o["metadata"].pop(k, None)
        json.dump(o, open(b, "w"), indent=2)
        print(sh("kubectl", "apply", "-f", "-", inp=doc).strip()); print(f"backup: {b}\nrollback: kubectl apply -f {b}")
if not APPLY: print("\nDRY RUN - nothing applied. Run again with --apply.")

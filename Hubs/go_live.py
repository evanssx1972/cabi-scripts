#!/usr/bin/env python3
"""Hub go-live, for any hub (replaces soc-go-live.sh). Dry run by default.
  set -a; source ~/.config/cabi/grafana.env; set +a
  python3 go_live.py noc            show what would change
  python3 go_live.py noc --apply    do it
1. Links : every link to one of the hub's source dashboards in the email scripts (names with digest/alert/health/report/email,
           under ~/scripts, ~/noc, ~/soc-digest, ~/logins) and the alert-email template is pointed at the hub tab. Backup first.
           Other files that mention those dashboards (setup scripts, importers) are listed but not changed.
           Changed scripts are pushed into the ConfigMaps that carry them; a changed alert template is applied with Helm.
2. Archive: the hub's source dashboards move to the "Archive" folder (still openable; the hub reads its snapshots)."""
import glob, json, os, re, shutil, subprocess, sys, time, ssl, urllib.request, importlib
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
import cabi_dash as K
args = [a for a in sys.argv[1:] if not a.startswith("--")]; APPLY = "--apply" in sys.argv
if not args: sys.exit(__doc__)
H = importlib.import_module(f"hubs.{args[0]}").HUB
G = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/"); TOK = os.environ.get("GRAFANA_TOKEN") or sys.exit("GRAFANA_TOKEN not set")
def api(m, p, b=None):
    r = urllib.request.Request(G + p, json.dumps(b).encode() if b is not None else None, method=m,
                               headers={"Authorization": f"Bearer {TOK}", "Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(r, context=ssl.create_default_context(), timeout=90))
MAP = {u: f"{H.uid}?dtab={K.slug(t.title)}" for t in H.tabs for u in t.sources}
print(f"{H.title}: {len(MAP)} source dashboards")

print("== 1. Links")
home = os.path.expanduser("~")
files = [os.path.join(home, "prom-stack-email.yaml")] + [f for d in ("scripts", "noc", "soc-digest", "logins") for ext in ("sh", "py", "yaml")
         for f in glob.glob(os.path.join(home, d, "**", f"*.{ext}"), recursive=True) if ".bak" not in f]
ALT = "|".join(sorted(map(re.escape, MAP), key=len, reverse=True))
BARE = re.compile(r"(?<![A-Za-z0-9_-])(" + ALT + r")(?![A-Za-z0-9_-])")      # digest scripts list dashboards by bare uid
URL = re.compile(r"(?<=/d/)(" + ALT + r")(?![A-Za-z0-9_-])")                   # everything else: only inside /d/<uid> links
def pat_for(f): return BARE if f.endswith(".sh") else URL
changed, other = [], []
EMAIL = re.compile(r"(digest|alert|health|report|email)", re.I)   # only the scripts that send emails are changed
for f in files:
    if not os.path.isfile(f): continue
    pat = pat_for(f); s = open(f, errors="replace").read(); n = len(pat.findall(s))
    if not n: continue
    if not (f.endswith("prom-stack-email.yaml") or EMAIL.search(os.path.basename(f))): other.append(f"{f} ({n})"); continue
    print(f"  {f}: {n} link(s)"); changed.append(f)
    if APPLY:
        shutil.copy2(f, f + ".bak-" + time.strftime("%Y%m%d-%H%M")); open(f, "w").write(pat.sub(lambda m: MAP[m.group(1)], s))
if not changed: print("  no links to change")
if other: print("  left alone (not an email script - check by hand if they hold dashboard links):\n    " + "\n    ".join(other))
if APPLY and changed:
    cms = json.loads(subprocess.run(["kubectl", "-n", "monitoring", "get", "cm", "-o", "json"], capture_output=True, text=True, check=True).stdout)["items"]
    for f in changed:
        if f.endswith("prom-stack-email.yaml"):
            subprocess.run(["helm", "upgrade", "prom-stack", "prometheus-community/kube-prometheus-stack", "-n", "monitoring", "--version", "82.10.3",
                            "--reuse-values", "-f", f], check=True, capture_output=True); print("  alert emails updated (prom-stack)"); continue
        k = os.path.basename(f)
        for cm in cms:
            if k in (cm.get("data") or {}):
                cm["data"][k] = open(f).read()
                for x in ("resourceVersion", "uid", "creationTimestamp", "managedFields"): cm["metadata"].pop(x, None)
                (cm["metadata"].get("annotations") or {}).pop("kubectl.kubernetes.io/last-applied-configuration", None)
                subprocess.run(["kubectl", "apply", "-f", "-"], input=json.dumps(cm), text=True, check=True, capture_output=True)
                print(f"  ConfigMap {cm['metadata']['name']} updated ({k})")

print("== 2. Archive")
af = next((f["uid"] for f in api("GET", "/api/folders?limit=1000") if f["title"] == "Archive"), None)
if not af and APPLY: af = api("POST", "/api/folders", {"title": "Archive"})["uid"]
for u, dest in sorted(MAP.items()):
    try: d = api("GET", f"/api/dashboards/uid/{u}")
    except Exception: print(f"  {u}: not found"); continue
    if d["meta"].get("folderUid") == af: print(f"  already archived: {d['dashboard']['title']}"); continue
    if APPLY:
        r = api("POST", "/api/dashboards/db", {"dashboard": d["dashboard"], "folderUid": af, "overwrite": True, "message": f"Archived - now /d/{dest}"})
        print(f"  archived: {d['dashboard']['title']} -> {r.get('status')}")
    else: print(f"  would archive: {d['dashboard']['title']} ({u}) -> /d/{dest}")
if not APPLY: print("Dry run - nothing changed. Run again with --apply.")

#!/usr/bin/env python3
"""Folder tidy-up: one numbered folder per hub, a Reference folder, Archive. Dry run by default.
  set -a; source ~/.config/cabi/grafana.env; set +a
  python3 tidy_folders.py            show the plan
  python3 tidy_folders.py --apply    do it
Renames keep each folder's id and permissions, so hubs, links and access are unaffected.
Empty folders are deleted only when they hold no dashboards and no Grafana alert rules."""
import json, os, ssl, sys, urllib.request, urllib.parse, urllib.error
G = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/"); TOK = os.environ.get("GRAFANA_TOKEN") or sys.exit("GRAFANA_TOKEN not set")
APPLY = "--apply" in sys.argv
RENAME = {"0. Management": "1. Service Health", "8. NOC": "2. NOC", "3. Kubernetes & AKS": "3. Kubernetes and cloud",
          "1. Start here": "4. Developers", "9. SOC": "5. SOC", "6. Helpdesk": "6. Service management", "Kubernetes (new)": "7. Reference"}
TO_REFERENCE = {"rYdddlPWk": "Node Exporter Full", "cert-manager": "cert-manager"}
TO_ARCHIVE = {"4XuMd2Iiz": "Kubernetes Cluster (Prometheus) - older copy of the Kubernetes views",
              "oWe9aYxmk": "1. Kubernetes Deployment Statefulset Daemonset metrics - older copy",
              "Kn5xm-gZk": "RabbitMQ-Overview - covered by the Developers hub", "2BCgsldGz": "Longhorn Example v1.1.0 - example dashboard"}
DELETE_IF_EMPTY = ["Kubernetes (new)", "2. Apps & releases", "4. Servers, network & backups", "5. Security", "7. Monitoring admin", "MarkLogic", "Kubernetes", "Apps & Infrastructure"]

def api(m, p, b=None):
    r = urllib.request.Request(G + p, json.dumps(b).encode() if b is not None else None, method=m,
                               headers={"Authorization": f"Bearer {TOK}", "Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(r, context=ssl.create_default_context(), timeout=90))
folders = {f["title"]: f for f in api("GET", "/api/folders?limit=1000")}
def dashboards_in(uid): return api("GET", "/api/search?" + urllib.parse.urlencode({"folderUIDs": uid, "type": "dash-db", "limit": 5000}))

print("== 1. Rename (keeps id and permissions)")
ref_title = "7. Reference"
for old, new in RENAME.items():
    f = folders.get(old)
    if not f: print(f"  {old}: not found" + (" (already renamed?)" if new in folders else "")); continue
    if new in folders: print(f"  {old}: '{new}' already exists - not renamed"); continue
    if old == "Kubernetes (new)":
        prov = [d["title"] for d in dashboards_in(f["uid"]) if api("GET", f"/api/dashboards/uid/{d['uid']}")["meta"].get("provisioned")]
        if prov:
            ref_title = old
            print(f"  {old}: NOT renamed - {len(prov)} dashboards in it are provisioned by Helm and would recreate '{old}' on restart."
                  f" It stays the Reference folder under its current name (rename later via the Grafana Helm values).")
            continue
    print(f"  {old}  ->  {new}")
    if APPLY:
        full = api("GET", f"/api/folders/{f['uid']}")
        api("PUT", f"/api/folders/{f['uid']}", {"title": new, "version": full.get("version"), "overwrite": True})

folders = {f["title"]: f for f in api("GET", "/api/folders?limit=1000")} if APPLY else folders
ref = folders.get(ref_title) or folders.get("Kubernetes (new)"); arc = folders.get("Archive")
print(f"== 2. Move dashboards ({ref_title} / Archive)")
for uid, why in list(TO_REFERENCE.items()) + list(TO_ARCHIVE.items()):
    dest = ref if uid in TO_REFERENCE else arc
    try: d = api("GET", f"/api/dashboards/uid/{uid}")
    except urllib.error.HTTPError: print(f"  {uid}: not found"); continue
    if d["meta"].get("folderUid") == dest["uid"]: print(f"  already there: {d['dashboard']['title']}"); continue
    if d["meta"].get("provisioned"): print(f"  {d['dashboard']['title']}: provisioned by Helm - cannot be moved here, left where it is"); continue
    print(f"  {d['dashboard']['title']}  ->  {dest['title']}" + ("" if uid in TO_REFERENCE else f"   ({why})"))
    if APPLY: api("POST", "/api/dashboards/db", {"dashboard": d["dashboard"], "folderUid": dest["uid"], "overwrite": True, "message": f"Moved to {dest['title']}"})

print("== 3. Delete empty folders")
try: rules = api("GET", "/api/v1/provisioning/alert-rules")
except Exception: rules = None
for t in DELETE_IF_EMPTY:
    f = folders.get(t)
    if not f: print(f"  {t}: not found"); continue
    ds = dashboards_in(f["uid"])
    nr = None if rules is None else sum(1 for r in rules if r.get("folderUID") == f["uid"])
    if ds or nr: print(f"  {t}: KEPT - holds {len(ds)} dashboards" + (f", {nr} alert rules" if nr else "") + (": " + ", ".join(d["title"] for d in ds[:5]) if ds else "")); continue
    if nr is None and APPLY: print(f"  {t}: KEPT - could not check for alert rules"); continue
    print(f"  {t}: empty - delete")
    if APPLY: api("DELETE", f"/api/folders/{f['uid']}")
if not APPLY: print("Dry run - nothing changed. Run again with --apply.")
else: print("Done. Next: copy the updated hub files and hub_permissions.py (they use the new folder names).")

#!/usr/bin/env python3
"""NOC wall screen: a Grafana playlist that cycles the hub overviews and the live maps, full screen, on a TV.
  set -a; source ~/.config/cabi/grafana.env; set +a
  python3 wall_playlist.py            show the playlist
  python3 wall_playlist.py --apply    create / update it and print the TV address
The TV's browser must be signed in as an account that can see Archive (the maps live there) - e.g. a dedicated
read-only account in the Platform team. Each page shows for INTERVAL; hubs open on their first tab."""
import json, os, ssl, sys, urllib.request
G = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/"); TOK = os.environ.get("GRAFANA_TOKEN") or sys.exit("GRAFANA_TOKEN not set")
NAME, INTERVAL = "NOC wall", "45s"
ITEMS = [("cabi-hub-health", "Service Health - executive summary"), ("cabi-hub-noc", "NOC overview"),
         ("cabi-network-map", "Network map"), ("cabi-vmware-map", "VMware map"), ("cabi-ad-map", "Active Directory map"),
         ("cabi-k8s-map", "Kubernetes map"), ("cabi-aks-network-map", "AKS network map"), ("cabi-iomart-map", "iOmart map"),
         ("cabi-backup-map", "Backup map"), ("cabi-estate-honeycomb", "Estate honeycomb"), ("cabi-hub-soc", "SOC overview")]
def api(m, p, b=None):
    r = urllib.request.Request(G + p, json.dumps(b).encode() if b is not None else None, method=m,
                               headers={"Authorization": f"Bearer {TOK}", "Content-Type": "application/json"})
    with urllib.request.urlopen(r, context=ssl.create_default_context(), timeout=60) as x:
        body = x.read(); return json.loads(body) if body else {}
items = []
for uid, label in ITEMS:
    try: api("GET", f"/api/dashboards/uid/{uid}"); items.append({"type": "dashboard_by_uid", "value": uid}); print(f"  {label} ({uid})")
    except Exception: print(f"  SKIPPED {label} ({uid}) - not found")
body = {"name": NAME, "interval": INTERVAL, "items": items}
if "--apply" not in sys.argv: print(f"Dry run - {len(items)} pages, {INTERVAL} each. Add --apply."); sys.exit(0)
cur = next((p for p in api("GET", "/api/playlists") if p.get("name") == NAME), None)
if cur: api("PUT", f"/api/playlists/{cur['uid']}", body); uid = cur["uid"]; print("Updated", NAME)
else: uid = api("POST", "/api/playlists", body)["uid"]; print("Created", NAME)
print(f"TV address (full screen, no menus):  {G.replace('http://127.0.0.1:3000', 'https://internal-grafana.cabi.org')}/playlists/play/{uid}?kiosk")

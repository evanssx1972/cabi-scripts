#!/usr/bin/env python3
"""Who can see which hub - sets Grafana folder permissions from the table below (replaces grafana-organise.sh).
  set -a; source ~/.config/cabi/grafana.env; set +a
  python3 hub_permissions.py            dry run: what each folder has now and what it will get
  python3 hub_permissions.py --apply    set it, then test every hub without signing in
Rules: the built-in Viewer / Editor roles (which anonymous visitors get) are kept ONLY on the open folders.
Teams get what the table says. Grants to named users (admin, service accounts, individuals) are kept as they are.
Dashboards inside restricted folders also lose any role grants of their own (old imports kept their own Viewer rights)."""
import json, os, sys, ssl, urllib.request, urllib.error, urllib.parse
G = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/"); TOK = os.environ.get("GRAFANA_TOKEN") or sys.exit("GRAFANA_TOKEN not set")
APPLY = "--apply" in sys.argv
V, E, A = 1, 2, 4
NAME = {1: "View", 2: "Edit", 4: "Admin"}
SM = ("Senior Management", V)
# folder -> (open to everyone incl. anonymous?, [(team, permission)])
POLICY = {
    "4. Developers":               (True,  [("Platform", E), SM]),                                   # Developers hub
    "7. Reference":                (True,  [("Platform", E), SM]),                                   # community reference dashboards
    "Kubernetes (new)":            (True,  [("Platform", E), SM]),                                   # Reference, if Helm still provisions it under this name
    "1. Service Health":           (False, [("Platform", E), ("Management", V), SM]),
    "2. NOC":                      (False, [("Platform", E), SM]),
    "3. Kubernetes and cloud":     (False, [("Platform", E), SM]),
    "5. SOC":                      (False, [("Security", E), ("Platform", E), SM]),
    "6. Service management":       (False, [("Platform", E), ("Helpdesk", V), ("Management", V), ("Security", V), SM]),
    "Archive":                     (False, [("Platform", E)]),                                       # old dashboards: platform team (+ security, below)
}
# the security team can see everything except the management folder (edit where the table already gives it edit)
for _t, (_o, _ts) in POLICY.items():
    if _t != "1. Service Health" and not any(t == "Security" for t, _ in _ts): _ts.append(("Security", V))
HUBS = ["cabi-hub-dev", "cabi-hub-health", "cabi-hub-noc", "cabi-hub-k8s", "cabi-hub-soc", "cabi-hub-service"]

def api(m, p, b=None, auth=True):
    h = {"Content-Type": "application/json"}
    if auth: h["Authorization"] = f"Bearer {TOK}"
    r = urllib.request.Request(G + p, json.dumps(b).encode() if b is not None else None, method=m, headers=h)
    return json.load(urllib.request.urlopen(r, context=ssl.create_default_context(), timeout=60))
teams = {t["name"]: t["id"] for t in api("GET", "/api/teams/search?perpage=500")["teams"]}
missing = {t for _, (_, ts) in POLICY.items() for t, _ in ts} - set(teams)
if missing: sys.exit(f"Teams not found in Grafana: {missing}")
folders = {f["title"]: f["uid"] for f in api("GET", "/api/folders?limit=1000")}

def who(i): return f"team {i['team']}" if i.get("team") else f"user {i['userLogin']}" if i.get("userLogin") else f"ROLE {i.get('role')}"
for title, (open_, ts) in POLICY.items():
    uid = folders.get(title)
    if not uid: print(f"-- {title}: folder not found, skipped"); continue
    cur = [i for i in api("GET", f"/api/folders/{uid}/permissions") if not i.get("inherited")]
    keep = [{"userId": i["userId"], "permission": i["permission"]} for i in cur if i.get("userId")]
    want = keep + [{"teamId": teams[t], "permission": p} for t, p in ts]
    if open_: want += [{"role": "Viewer", "permission": V}]
    now = sorted(f"{who(i)} {NAME.get(i['permission'])}" for i in cur)
    new = sorted([f"user {i['userLogin']} {NAME.get(i['permission'])}" for i in cur if i.get("userId")] + [f"team {t} {NAME[p]}" for t, p in ts] + (["ROLE Viewer View"] if open_ else []))
    gone = [x for x in now if x not in new]; added = [x for x in new if x not in now]
    print(f"-- {title} ({'open to everyone' if open_ else 'restricted'})" + ("" if gone or added else ": already right"))
    for x in gone: print(f"     remove {x}")
    for x in added: print(f"     add    {x}")
    if APPLY and (gone or added): api("POST", f"/api/folders/{uid}/permissions", {"items": want})
    if not open_:          # dashboards that carry their own role grants
        for d in api("GET", "/api/search?" + urllib.parse.urlencode({"folderUIDs": uid, "type": "dash-db", "limit": 5000})):
            try: dp = api("GET", f"/api/dashboards/uid/{d['uid']}/permissions")
            except urllib.error.HTTPError: continue
            own = [i for i in dp if not i.get("inherited")]
            if any(i.get("role") for i in own):
                print(f"     dashboard '{d['title']}': remove its own role grants")
                if APPLY:
                    items = [{k: i[k] for k in ("userId", "teamId") if i.get(k)} | {"permission": i["permission"]} for i in own if not i.get("role")]
                    api("POST", f"/api/dashboards/uid/{d['uid']}/permissions", {"items": items})
if not APPLY: print("Dry run - nothing changed. Run again with --apply."); sys.exit(0)

print("== Test without signing in (open hub = 200, restricted = 401/403/404)")
for h in HUBS:
    try: urllib.request.urlopen(urllib.request.Request(f"{G}/api/dashboards/uid/{h}"), context=ssl.create_default_context(), timeout=30); code = 200
    except urllib.error.HTTPError as e: code = e.code
    ok = (code == 200) == (h == "cabi-hub-dev")
    print(f"  {h}: {code}  {'OK' if ok else 'WRONG - check this one'}")

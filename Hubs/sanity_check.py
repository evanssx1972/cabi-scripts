#!/usr/bin/env python3
"""Sanity check after the move to hubs - read-only, changes nothing.
  set -a; source ~/.config/cabi/grafana.env; set +a
  python3 sanity_check.py            (run in ~/hubs, after publish_hubs.py all --apply so build/ is current)
1. Nothing left behind  - every dashboard in Grafana is a hub, archived (and used by a hub), community reference, or listed as UNHOMED
2. Every panel carried  - each source dashboard's panels and queries are in its hub (only heading text blocks are expected to go)
3. Hubs as published    - the live hub has as many panels as was built
4. Picker variables     - two source dashboards using the same variable name differently (one would show the wrong data)
5. Links                - hub links that still open an archived dashboard instead of a hub tab
6. Live numbers         - tiles whose query returns nothing right now (a stopped collector or a broken query)"""
import glob, json, os, re, ssl, sys, urllib.request, urllib.parse, importlib
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
import cabi_dash as K
G = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/"); TOK = os.environ.get("GRAFANA_TOKEN") or sys.exit("GRAFANA_TOKEN not set")
def api(p):
    r = urllib.request.Request(G + p, headers={"Authorization": f"Bearer {TOK}"})
    return json.load(urllib.request.urlopen(r, context=ssl.create_default_context(), timeout=90))
hubs = {f[:-3]: importlib.import_module(f"hubs.{f[:-3]}").HUB for f in sorted(os.listdir(os.path.join(HERE, "hubs"))) if f.endswith(".py") and not f.startswith("_")}
HOME = {u: (h.uid, t.title) for h in hubs.values() for t in h.tabs for u in t.sources}
HUBIDS = {h.uid for h in hubs.values()}
issues = 0
def bad(msg):
    global issues; issues += 1; print("  ! " + msg)

print("== 1. Nothing left behind")
allds = api("/api/search?type=dash-db&limit=5000")
REF = {"7. Reference", "Kubernetes (new)", "Kubernetes", "Apps & Infrastructure"}
counts = {"hub": 0, "archived, in a hub": 0, "community reference": 0}
for d in allds:
    u, f = d["uid"], d.get("folderTitle", "General")
    if u in HUBIDS: counts["hub"] += 1
    elif u in HOME: counts["archived, in a hub"] += 1; (f != "Archive") and bad(f"{d['title']} ({u}) is in a hub but still in folder '{f}', not Archive")
    elif f in REF: counts["community reference"] += 1
    else: bad(f"UNHOMED: {d['title']} ({u}) in '{f}' is in no hub")
print("  " + ", ".join(f"{v} {k}" for k, v in counts.items()))
for u in HOME:
    if not any(d["uid"] == u for d in allds): bad(f"hub source {u} no longer exists in Grafana (its snapshot is still used)")

def exprs(panels):
    out = set()
    for p in panels:
        for t in p.get("targets", []) or []:
            e = t.get("expr") or t.get("url") or t.get("query")
            if e: out.add(re.sub(r"\s+", " ", str(e)).strip())
    return out
print("== 2. Every panel carried")
built = {}
for n, h in hubs.items():
    f = os.path.join(HERE, "build", f"{n}.json")
    if not os.path.exists(f): bad(f"build/{n}.json missing - run publish_hubs.py {n} first"); continue
    built[n] = json.load(open(f))
    he = exprs(built[n]["panels"]); total = miss = 0; _, ren = K.merge_vars(h.sources)
    for uid, s in h.sources.items():
        ps = [p for _, sec, _ in s.sections(split_on_headings=True) for p in sec]
        if uid in ren: ps = [K.rename_vars(p, ren[uid]) for p in ps]       # pickers kept separate: compare with the renamed queries
        se = exprs(ps); m = se - he; total += len(se); miss += len(m)
        heads = sum(1 for p in s.d.get("panels", []) if p.get("type") == "text" and K.Source._heading(p))
        if m:
            for e in list(m)[:3]: bad(f"{h.title}: query from {s.title} not in hub: {e[:110]}")
        print(f"  {h.title:32} <- {s.title[:45]:45} {len(ps):4} panels, {len(se):4} queries, {len(m)} missing" + (f" ({heads} heading blocks became section titles)" if heads else ""))
    print(f"  {h.title}: {total - miss} of {total} source queries present")

print("== 3. Hubs as published")
for n, h in hubs.items():
    if n not in built: continue
    try:
        vs = [x["version"] for x in api("/apis/dashboard.grafana.app").get("versions", [])]
        ver = next(v for v in ("v2", "v2beta1", "v2alpha1") if v in vs)
        live = api(f"/apis/dashboard.grafana.app/{ver}/namespaces/default/dashboards/{h.uid}")
        n_live, n_built = len(live["spec"].get("elements", {})), len(built[n]["panels"])
        (n_live == n_built) or bad(f"{h.title}: live hub has {n_live} panels, build has {n_built} - republish")
        print(f"  {h.title}: {n_live} panels live, {len(live['spec']['layout']['spec']['tabs'])} tabs")
    except Exception as x: bad(f"{h.title}: could not read the live hub ({x})")

print("== 4. Picker variables")
for n, h in hubs.items():
    if n not in built: continue
    have = {v.get("name") for v in built[n].get("templating", {}).get("list", [])}; seen, sep = {}, 0
    for uid, s in h.sources.items():
        for v in s.templating:
            k = v.get("name")
            if k in seen and seen[k][1] != K.var_key(v):
                if f"{k}_{K.var_suffix(uid)}" in have: sep += 1
                else: bad(f"{h.title}: variable ${k} differs between {seen[k][0]} and {s.title} and is not kept separate - republish")
            seen.setdefault(k, (s.title, K.var_key(v)))
    print(f"  {h.title}: {len(have)} variables" + (f", {sep} kept separate where two dashboards used the same name" if sep else ""))

print("== 5. Links")
archived = {d["uid"]: d["title"] for d in allds if d.get("folderTitle") == "Archive"}
for n, b in built.items():
    left = sorted({u for u in re.findall(r"/d/([A-Za-z0-9_-]+)", json.dumps(b)) if u in archived})
    for u in left: bad(f"{hubs[n].title}: a link still opens archived '{archived[u]}' ({u})")
    print(f"  {hubs[n].title}: {'no links to archived dashboards' if not left else str(len(left)) + ' archived dashboards still linked'}")

print("== 6. Live numbers (tiles with no data right now)")
PROMDS = K.PROM["uid"]
def q(expr):
    r = api(f"/api/datasources/proxy/uid/{PROMDS}/api/v1/query?" + urllib.parse.urlencode({"query": expr}))
    return len(r.get("data", {}).get("result", []))
for n, b in built.items():
    vals = {}
    for v in b.get("templating", {}).get("list", []):
        c = (v.get("current") or {}).get("value")
        c = c[0] if isinstance(c, list) and c else c
        vals[v.get("name")] = ".*" if c in (None, "", "$__all", "All") else str(c)
    empty = []
    for p in b["panels"]:
        if p.get("type") not in K.TILE_TYPES: continue
        if str(((p.get("fieldConfig") or {}).get("defaults") or {}).get("noValue", "")) == "0": continue   # empty = nothing to count, shown as 0
        for t in p.get("targets", []):
            e = t.get("expr")
            if not e or (t.get("datasource") or {}).get("type") not in (None, "prometheus"): continue
            e = re.sub(r"\$\{?__(range|interval|rate_interval)[^}\s]*\}?", "1h", e)
            e = re.sub(r"\$\{?([A-Za-z_]\w*)(:\w+)?\}?", lambda m: vals.get(m.group(1), ".*"), e)
            try: n_res = q(e)
            except Exception: n_res = -1
            if n_res <= 0: empty.append((t.get("legendFormat") or p.get("title") or "?") + ("" if n_res == 0 else " (query error)"))
    print(f"  {hubs[n].title}: {len(empty)} tiles with no data" + (": " + "; ".join(empty[:12]) + (" ..." if len(empty) > 12 else "") if empty else ""))
print(f"\n{issues} issue(s) found." + ("" if issues else " Nothing missed."))

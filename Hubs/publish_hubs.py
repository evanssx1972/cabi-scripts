#!/usr/bin/env python3
"""Publishes CABI hubs (hubs/<name>.py, each defining HUB) to Grafana 13 as tabbed dashboards.
  set -a; source ~/.config/cabi/grafana.env; set +a
  python3 publish_hubs.py soc --snapshot      copy the live dashboards the SOC hub is built from into sources/ (do this when one changes)
  python3 publish_hubs.py soc                 dry run: tabs, sections, panel counts, query check; writes build/soc.json
  python3 publish_hubs.py soc --apply         publish (creates or updates the hub; the source dashboards are not touched)
  python3 publish_hubs.py all --apply         every hub in hubs/
How: panels are restyled and renumbered, links to the old dashboards are pointed at the hub tab instead, then Grafana itself
converts them (a short-lived "<uid>-stage" dashboard) and the tab layout is put round them. Nothing is hand-written in the new format."""
import copy, importlib, json, os, re, sys, ssl, urllib.request, urllib.error, urllib.parse
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
G = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/"); TOK = os.environ.get("GRAFANA_TOKEN")
APPLY, SNAP = "--apply" in sys.argv, "--snapshot" in sys.argv
names = [a for a in sys.argv[1:] if not a.startswith("--")] or sys.exit(__doc__)
if "all" in names: names = sorted(f[:-3] for f in os.listdir(os.path.join(HERE, "hubs")) if f.endswith(".py") and not f.startswith("_"))
if (APPLY or SNAP) and not TOK: sys.exit("GRAFANA_TOKEN not set - run: set -a; source ~/.config/cabi/grafana.env; set +a")

def api(method, path, body=None):
    req = urllib.request.Request(G + path, json.dumps(body).encode() if body is not None else None, method=method,
                                 headers={"Authorization": f"Bearer {TOK}", "Content-Type": "application/json", "Accept": "application/json"})
    try: return json.load(urllib.request.urlopen(req, context=ssl.create_default_context(), timeout=90))
    except urllib.error.HTTPError as e: e.body = e.read().decode(errors="replace"); raise

# ---- snapshot: hub files name their sources; fetch each live dashboard into sources/<uid>.json
if SNAP:
    for n in names:
        src = open(os.path.join(HERE, "hubs", f"{n}.py")).read()
        for uid in sorted(set(re.findall(r"['\"]((?:cabi-|ad-|k8s-)[A-Za-z0-9_-]+|ServerUpdates)['\"]", src))):
            if uid.startswith("cabi-hub-"): continue
            try: d = api("GET", f"/api/dashboards/uid/{urllib.parse.quote(uid)}")
            except urllib.error.HTTPError as e: print(f"  {uid}: HTTP {e.code} - skipped"); continue
            json.dump(d, open(os.path.join(HERE, "sources", f"{uid}.json"), "w"), indent=1)
            print(f"  snapshot {uid}: {d['dashboard'].get('title')} (v{d['dashboard'].get('version')})")
    if not APPLY: print("Snapshots saved. Now run without --snapshot (dry run) or with --apply."); sys.exit(0)

import cabi_dash as K
try: import promql_parser
except ImportError: promql_parser = None
VER = None
def v2():
    global VER
    if not VER:
        vs = [x["version"] for x in api("GET", "/apis/dashboard.grafana.app").get("versions", [])]
        VER = next((v for v in ("v2", "v2beta1", "v2alpha1") if v in vs), None) or sys.exit(f"No v2 dashboard API ({vs})")
    return f"/apis/dashboard.grafana.app/{VER}/namespaces/default/dashboards"

ALL = sorted(f[:-3] for f in os.listdir(os.path.join(HERE, "hubs")) if f.endswith(".py") and not f.startswith("_"))
every = {}
for n in ALL:
    try: every[n] = importlib.import_module(f"hubs.{n}").HUB
    except SystemExit as e:
        if n in names: raise
        print(f"  (hub {n} not loaded for links: {e})")
hubs = {n: every[n] for n in names}
# where every source dashboard now lives, across ALL hubs: old uid -> (hub uid, tab slug)  (so tiles and links jump to the right hub tab)
HOME = {u: (h.uid, K.slug(t.title)) for h in every.values() for t in h.tabs for u in t.sources}

def build(h):
    panels, idmap, nid = [], {}, [0]
    # picker variables: when two source dashboards use the same name for different things, the later one is renamed
    # (e.g. VMware's $dc becomes $dc_vmware) and its panels are pointed at the new name, so each keeps its own picker
    tmpl, renames = K.merge_vars(h.sources)
    def take(p):
        nid[0] += 1; src = p.pop("_src", None)
        if src: idmap.setdefault(src[0], {})[str(src[1])] = nid[0]
        if src and src[0] in renames: p = K.rename_vars(p, renames[src[0]])
        if p.get("type") in K.MAP_TYPES: MAPH[nid[0]] = map_height(p)
        p = K.restyle(p); p["id"] = nid[0]; p.pop("gridPos", None); p.pop("libraryPanel", None); panels.append(p); return nid[0]
    plan = []      # [(tab title, [subtab: (title, [(section title, tiles, maps, rest)])])]
    for t in h.tabs:
        subs = t.subtabs or [t]
        out = []
        for s in subs:
            secs = []
            for sec in s.sections:
                tiles = [take(p) for p in sec.panels if p.get("type") in K.TILE_TYPES]
                maps = [take(p) for p in sec.panels if p.get("type") in K.MAP_TYPES]
                rest = [take(p) for p in sec.panels if p.get("type") not in K.TILE_TYPES | K.MAP_TYPES]
                if tiles or maps or rest: secs.append((sec.title, tiles, maps, rest, sec.folded))
            if secs: out.append((s.title, secs))
        plan.append((t.title, out, bool(t.subtabs)))
    # links to the old dashboards -> the hub tab (viewPanel ids follow the renumbering)
    pat = re.compile(r"/d/(" + "|".join(map(re.escape, sorted(HOME, key=len, reverse=True))) + r")(?![A-Za-z0-9_-])(?:/[A-Za-z0-9_-]+)?(\?[^\"\\\s)\]]*)?") if HOME else None
    def relink(m):
        uid, q = m.group(1), (m.group(2) or "")[1:]; hub, tab = HOME[uid]; keep = []
        for part in q.split("&"):
            if not part or part.startswith(("dtab=", "orgId=")): continue
            if part.startswith("viewPanel="):
                v = part.split("=", 1)[1].removeprefix("panel-"); n = idmap.get(uid, {}).get(v)
                if n: keep.append(f"viewPanel=panel-{n}")
            else: keep.append(part)
        return f"/d/{hub}?" + "&".join([f"dtab={tab}"] + keep)
    if pat: panels[:] = json.loads(pat.sub(relink, json.dumps(panels)))
    for u, r in renames.items(): print("  picker variables kept separate for " + h.sources[u].title + ": " + ", ".join(f"${a} -> ${b}" for a, b in r.items()))
    for i, p in enumerate(panels): p["gridPos"] = {"x": 0, "y": i * 8, "w": 24, "h": 8}
    stage = {"uid": f"{h.uid}-stage", "title": f"{h.title} (publishing - do not use)", "tags": ["hub-staging"], "schemaVersion": 41,
             "time": {"from": h.time, "to": "now"}, "refresh": h.refresh, "templating": {"list": list(tmpl.values())}, "panels": panels,
             "annotations": {"list": [{"builtIn": 1, "name": "Annotations & Alerts", "type": "dashboard", "enable": True, "hide": True,
                                       "iconColor": "rgba(0, 211, 255, 1)", "datasource": {"type": "grafana", "uid": "-- Grafana --"}}] + h.annotations}}
    return plan, stage

def check(stage):
    bad = 0
    if not promql_parser: return "promql_parser not installed - queries not checked (pip install promql-parser)"
    for p in stage["panels"]:
        for t in p.get("targets", []):
            e = t.get("expr")
            if not e or (t.get("datasource") or {}).get("type") not in (None, "prometheus"): continue
            e = re.sub(r"\$\{?__(range|interval|rate_interval)[^}\s]*\}?", "5m", e); e = re.sub(r"\$\{?[A-Za-z_]\w*(:\w+)?\}?", "x", e)
            try: promql_parser.parse(e)
            except Exception as x: bad += 1; print(f"    query problem in '{p.get('title') or (t.get('legendFormat') or '')}': {str(x)[:100]}")
    return f"{bad} query problems"

MAPH = {}   # panel id -> height in px for maps (each map keeps the height it was drawn at, so nothing is cut off)
def map_height(p):
    """The source panel's own height (grid units of 30 px + 8 px gap), or for a canvas the lowest element + title bar."""
    h = 0
    gh = (p.get("gridPos") or {}).get("h")
    if gh: h = gh * 38 - 8
    if p.get("type") == "canvas":
        els = (((p.get("options") or {}).get("root") or {}).get("elements")) or []
        bottoms = [((e.get("placement") or {}).get("top") or 0) + ((e.get("placement") or {}).get("height") or 0) for e in els]
        if bottoms: h = max(h, max(bottoms) + 60)
    return max(int(h), K.MAP_H) if h else K.MAP_H

def item(k): return {"kind": "AutoGridLayoutItem", "spec": {"element": {"kind": "ElementReference", "name": k}}}
def grid(keys, cols, mode, h=None):
    g = {"maxColumnCount": cols, "columnWidthMode": "narrow" if cols > 1 else "standard", "rowHeightMode": mode, "fillScreen": False, "items": [item(k) for k in keys]}
    if h: g["rowHeight"] = h
    return {"kind": "AutoGridLayout", "spec": g}
def row(title, layout, hide=False, folded=False):
    return {"kind": "RowsLayoutRow", "spec": {"title": title, "collapse": folded, "hideHeader": hide or not title, "layout": layout}}
def section_rows(title, tiles, maps, rest, folded, key):
    lays = ([grid([key[i] for i in tiles], K.COLS, "short")] if tiles else []) + \
           [grid([key[i]], 1, "custom", MAPH.get(i, K.MAP_H)) for i in maps] + \
           ([grid([key[i] for i in rest], 1, "custom", K.TABLE_H)] if rest else [])
    if folded and title:                 # a folded section must fold as one: its parts become rows inside one titled row
        inner = lays[0] if len(lays) == 1 else {"kind": "RowsLayout", "spec": {"rows": [row("", l, hide=True) for l in lays]}}
        return [row(title, inner, folded=True)]
    return [row(title if i == 0 else "", l, hide=i > 0) for i, l in enumerate(lays)]
def layout(plan, key):
    tabs = []
    for title, subs, nested in plan:
        if nested:
            inner = [{"kind": "TabsLayoutTab", "spec": {"title": st, "layout": {"kind": "RowsLayout", "spec": {"rows": [r for s in secs for r in section_rows(*s, key)]}}}} for st, secs in subs]
            lay = {"kind": "TabsLayout", "spec": {"tabs": inner}}
        else:
            lay = {"kind": "RowsLayout", "spec": {"rows": [r for s in subs[0][1] for r in section_rows(*s, key)]}} if subs else {"kind": "RowsLayout", "spec": {"rows": []}}
        tabs.append({"kind": "TabsLayoutTab", "spec": {"title": title, "layout": lay}})
    return {"kind": "TabsLayout", "spec": {"tabs": tabs}}

def folder_uid(title):
    for f in api("GET", "/api/folders?limit=1000"):
        if f["title"] == title: return f["uid"]
    sys.exit(f"Folder '{title}' not found")

os.makedirs(os.path.join(HERE, "build"), exist_ok=True)
for n, h in hubs.items():
    plan, stage = build(h)
    print(f"{h.title}  (uid {h.uid}, folder '{h.folder}'): {len(stage['panels'])} panels, {len(stage['templating']['list'])} variables")
    for title, subs, nested in plan:
        if nested: print(f"  tab {title}: sub-tabs " + ", ".join(f"{st} ({sum(len(a)+len(b)+len(c) for _, a, b, c, _ in secs)})" for st, secs in subs))
        else: print(f"  tab {title}: " + ", ".join(f"{s[0] or '-'} ({len(s[1])} tiles, {len(s[2]) + len(s[3])} full width{', folded' if s[4] else ''})" for s in (subs[0][1] if subs else [])))
    print("  " + check(stage))
    json.dump(stage, open(os.path.join(HERE, "build", f"{n}.json"), "w"), indent=1)
    if not APPLY: print(f"  dry run - wrote build/{n}.json; add --apply to publish"); continue
    fu = folder_uid(h.folder)
    api("POST", "/api/dashboards/db", {"dashboard": stage, "folderUid": fu, "overwrite": True, "message": "hub staging"})
    try:
        conv = api("GET", f"{v2()}/{stage['uid']}"); c = (conv.get("status") or {}).get("conversion") or {}
        if c.get("failed"): sys.exit(f"  Grafana could not convert the panels: {c.get('error')}")
        spec = conv["spec"]; key = {}
        for k, el in spec.get("elements", {}).items(): key[(el.get("spec") or {}).get("id")] = k
        missing = [p["id"] for p in stage["panels"] if p["id"] not in key]
        if missing: sys.exit(f"  {len(missing)} panels were not converted (ids {missing[:10]}) - nothing published")
        spec = copy.deepcopy(spec); spec["title"] = h.title; spec["description"] = h.description; spec["tags"] = h.tags
        spec["layout"] = layout(plan, key)
        ts = spec.setdefault("timeSettings", {}); ts.update({"from": h.time, "to": "now", "autoRefresh": h.refresh})
        doc = {"apiVersion": f"dashboard.grafana.app/{VER}", "kind": "Dashboard",
               "metadata": {"name": h.uid, "annotations": {"grafana.app/folder": fu}}, "spec": spec}
        json.dump(doc, open(os.path.join(HERE, "build", f"{n}-v2.json"), "w"), indent=1)
        try:
            cur = api("GET", f"{v2()}/{h.uid}"); doc["metadata"]["resourceVersion"] = cur["metadata"]["resourceVersion"]
            api("PUT", f"{v2()}/{h.uid}", doc); what = "Updated"
        except urllib.error.HTTPError as e:
            if e.code != 404: sys.exit(f"  HTTP {e.code}: {e.body[:600]}")
            api("POST", v2(), doc); what = "Created"
        print(f"  {what}: {G}/d/{h.uid}")
    finally:
        try: api("DELETE", f"/api/dashboards/uid/{stage['uid']}")
        except Exception: print(f"  (could not remove {stage['uid']} - delete it in Grafana)")

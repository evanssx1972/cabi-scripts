"""AD Map v2 - Grafana Canvas: CABI Active Directory sites, domain controllers and replication to the HQ hub, live.
DC bar: green OK, orange data stale (collector > 1 h), red replication failing, dark red DOWN, grey no data.
Line (site <-> HQ): worst consecutive replication failures between that site's DCs and the HQ DCs (green 0, red 1+, grey no data).
Sites are coloured by region. Data: CABI AD collector on each DC via windows_exporter (job="windows", instance = short DC name, lower case)."""
import json, sys
DS = {"type": "prometheus", "uid": "${datasource}"}
OUT = sys.argv[1] if len(sys.argv) > 1 else "ad-map-dashboard.json"
targets, overrides, elements = [], [], []
ref = iter([chr(65 + i) for i in range(26)] + [a + b for a in "ABCD" for b in "ABCDEFGHIJKLMNOPQRSTUVWXYZ"])
OKC, WARN, BAD, DOWN, GREY = "#2f7d45", "#a8761c", "#a83232", "#5c1414", "#3a4252"
G_OK, G_WARN, G_BAD = "#56c271", "#f2a33a", "#ef5350"                 # bright, for numbers and lines
ADD = "/d/ad-domain-controllers"
W = 'job="windows"'
ICON = lambda n: f"img/icons/unicons/{n}.svg"
REGION = {"uk": ("#5b8ad6", "rgba(91,138,214,0.10)"), "eu": ("#a07be0", "rgba(160,123,224,0.10)"),
          "asia": ("#e0974f", "rgba(224,151,79,0.10)"), "africa": ("#d9b84a", "rgba(217,184,74,0.10)")}

def q(expr, legend):
    targets.append({"datasource": DS, "expr": expr, "legendFormat": legend, "refId": next(ref), "instant": True, "range": False})
def style(field, steps, mappings=None, unit=None, link=None, decimals=0):
    props = [{"id": "color", "value": {"mode": "thresholds"}},
             {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": c, "value": v} for v, c in steps]}}]
    if mappings: props.append({"id": "mappings", "value": mappings})
    if unit: props.append({"id": "unit", "value": unit})
    if decimals is not None: props.append({"id": "decimals", "value": decimals})
    if link: props.append({"id": "links", "value": [{"title": link[0], "url": link[1], "targetBlank": False}]})
    overrides.append({"matcher": {"id": "byName", "options": field}, "properties": props})
def el(name, typ, x, y, w, h, text=None, field=None, bg=None, bgfield=None, color="#ffffff", colorfield=None, size=13,
       border=None, borderfield=None, bw=1, radius=6, align="center", conns=None):
    cfg = {"align": align, "valign": "middle", "color": {"fixed": color, **({"field": colorfield} if colorfield else {})}, "size": size,
           "text": {"mode": "field", "field": field, "fixed": ""} if field else {"mode": "fixed", "fixed": text or ""}}
    e = {"type": typ, "name": name, "config": cfg,
         "background": {"color": {"field": bgfield, "fixed": bg or "transparent"}} if bgfield else {"color": {"fixed": bg or "transparent"}},
         "border": {"color": {"fixed": border or "transparent", **({"field": borderfield} if borderfield else {})},
                    "width": bw if (border or borderfield) else 0, "radius": radius},
         "constraint": {"horizontal": "left", "vertical": "top"}, "placement": {"left": x, "top": y, "width": w, "height": h}}
    if conns: e["connections"] = conns
    elements.append(e); return e
def icon(name, path, x, y, s, fill="#c7cbd3", fillfield=None):
    elements.append({"type": "icon", "name": name, "config": {"path": {"mode": "fixed", "fixed": ICON(path)},
                     "fill": {"fixed": fill, **({"field": fillfield} if fillfield else {})}},
                     "background": {"color": {"fixed": "transparent"}}, "border": {"color": {"fixed": "transparent"}, "width": 0},
                     "constraint": {"horizontal": "left", "vertical": "top"}, "placement": {"left": x, "top": y, "width": s, "height": s}})
def line(to, sx, sy, tx, ty, field=None, dash=False, both=True, width=4):
    c = {"source": {"x": sx, "y": sy}, "target": {"x": tx, "y": ty}, "targetName": to, "path": "straight",
         "color": {"fixed": "#6b7280"}, "size": {"fixed": width, "min": 1, "max": 10}, "direction": "both" if both else "forward"}
    if field: c["color"]["field"] = field
    if dash: c["lineStyle"] = {"style": "dashed"}
    return c

def dc(name, x, y, w):
    """DC status bar: -1 no data, 0 OK, 1 stale, 2 replication failing, 3 down"""
    f = "dc " + name; i = f'instance="{name}"'
    q('max('
      f'label_replace((max(up{{{W},{i}}}) == bool 0) * 3, "k", "a", "", "") or '
      f'label_replace((max(addc_replication_consecutive_failures{{{W},{i}}}) > bool 0) * 2, "k", "b", "", "") or '
      f'label_replace((time() - max(addc_collector_last_run_timestamp_seconds{{{W},{i}}}) > bool 3600), "k", "c", "", "") or '
      'label_replace(vector(-1), "k", "d", "", ""))', f)
    N = name.upper()
    style(f, [(None, GREY), (0, OKC), (1, WARN), (2, BAD), (3, DOWN)],
          mappings=[{"type": "value", "options": {"-1": {"text": f"{N}  ·  no data", "index": 0}, "0": {"text": f"{N}  ·  OK", "index": 1},
                     "1": {"text": f"{N}  ·  data stale", "index": 2}, "2": {"text": f"{N}  ·  REPLICATION FAILING", "index": 3},
                     "3": {"text": f"{N}  ·  DOWN", "index": 4}}}],
          link=("Domain Controllers dashboard - " + N, ADD + "?var-instance=" + name))
    el(name, "metric-value", x, y, w, 28, field=f, bgfield=f, bg=GREY, size=12, radius=14)
    icon(name + " ico", "server", x + 8, y + 6, 16, fill="#ffffff")

def site(key, title, region, x, y, w, h, dcs):
    edge, tint = REGION[region]
    box = el("site " + key, "rectangle", x, y, w, h, bg=tint if dcs else "rgba(120,120,120,0.05)", border=edge if dcs else "#4a4f5a", bw=2 if dcs else 1, radius=10)
    icon("ico " + key, "building", x + 10, y + 7, 16, fill=edge if dcs else "#7a808a")
    el("title " + key, "text", x + 32, y + 4, w - 42, 22, text=title, color=edge if dcs else "#9aa0aa", size=14, align="left")
    for j, d in enumerate(dcs): dc(d, x + 10, y + 32 + j * 34, w - 20)
    if not dcs: el("nodc " + key, "text", x + 10, y + 32, w - 20, 22, text="No DC  -  users sign in over the WAN", color="#8e95a3", size=11, align="left")
    return box

# ---------------- header ----------------
icon("hdr ico", "sitemap", 12, 8, 30, fill="#8ab4ff")
el("hdr", "text", 50, 4, 700, 26, text="Active Directory  ·  cabi.org", color="#e6e9ef", size=20, align="left")
el("hdr2", "text", 50, 30, 900, 18, text="Single forest and domain (2016 level)  ·  13 DCs in 10 sites  ·  12 sites replicate through the Wallingford hub", color="#8e95a3", size=12, align="left")

# ---------------- KPI cards ----------------
def card(key, label, ico, expr, steps, x, unit=None):
    q(expr, key); style(key, steps, unit=unit, link=("Domain Controllers dashboard", ADD))
    el(key + " card", "rectangle", x, 60, 160, 66, bg="#161a22", borderfield=key, border="#3a4252", bw=2, radius=10)
    icon(key + " ico", ico, x + 10, 68, 16, fill="#9aa0aa", fillfield=key)
    el(key + " lbl", "text", x + 30, 66, 126, 18, text=label, color="#aab0ba", size=11, align="left")
    el(key, "metric-value", x + 6, 88, 148, 32, field=key, colorfield=key, color="#e6e9ef", size=22, radius=6)
C = [("t dcs", "DCs reporting", "server", f'count(max by (instance) (addc_info{{{W}}}))', [(None, G_BAD), (13, G_OK)]),
     ("t down", "DCs down", "exclamation-triangle", f'count(max by (instance) (up{{{W},instance=~"(?i).*-dc.*"}}) == 0) or vector(0)', [(None, G_OK), (1, G_BAD)]),
     ("t repl", "Failing replication", "sync", f'count(max by (instance) (addc_replication_consecutive_failures{{{W}}}) > 0) or vector(0)', [(None, G_OK), (1, G_BAD)]),
     ("t age", "Oldest link", "clock-nine", f'max(time() - addc_replication_last_success_timestamp_seconds{{{W}}})', [(None, G_OK), (3600, G_WARN), (21600, G_BAD)], "s"),
     ("t lock", "Lockouts 24h", "lock", 'sum(increase(addc_auth_failures_total{job="ad-dc",type="lockout"}[24h])) or vector(0)', [(None, G_OK), (1, G_WARN), (20, G_BAD)]),
     ("t cert", "Certs < 30 days", "shield", f'count(max by (instance) (addc_certificate_not_after_timestamp_seconds{{{W}}}) - time() < 30 * 86400) or vector(0)', [(None, G_OK), (1, G_WARN)])]
for i, c in enumerate(C):
    card(c[0], c[1], c[2], c[3], c[4], 10 + i * 170, *(c[5:] if len(c) > 5 else []))

# ---------------- Entra ID ----------------
el("entra", "rectangle", 1060, 50, 330, 70, bg="#1d3560", border="#5b8ad6", bw=2, radius=14)
icon("entra ico", "cloud", 1074, 63, 26, fill="#8ab4ff")
el("entra t", "text", 1108, 56, 276, 24, text="Entra ID  ·  tenant cabi.org", color="#e6e9ef", size=15, align="left")
el("entra t2", "text", 1108, 82, 276, 30, text="Entra Connect sync · seamless SSO", color="#aab8d6", size=11, align="left")

# ---------------- HQ hub ----------------
el("site HQ", "rectangle", 690, 270, 400, 230, bg="rgba(91,138,214,0.16)", border="#7fa8ff", bw=3, radius=14,
   conns=[line("entra", 0.3, 1, -0.5, -1, both=False, width=3)])
icon("ico HQ", "building", 704, 279, 20, fill="#8ab4ff")
el("title HQ", "text", 732, 276, 346, 26, text="CABIHQ  ·  UK Wallingford  (hub)", color="#cfe0ff", size=16, align="left")
dc("hq-dc001", 710, 312, 360)
el("fsmo1", "text", 710, 342, 360, 24, text="★ PDC · RID · Infrastructure   ·   not a Global Catalog", color="#c7cbd3", size=11)
dc("hq-dc002", 710, 378, 360)
el("fsmo2", "text", 710, 408, 360, 24, text="★ Schema · Domain naming   ·   Global Catalog", color="#c7cbd3", size=11)
el("hq note", "text", 710, 452, 360, 30, text="Site links: cost 100 · replicate every 15 min", color="#8e95a3", size=10)

# ---------------- sites ----------------
HQDC = "hq-dc001|hq-dc002"
def link_field(key, dcs):
    if not dcs: return None
    f = "link " + key; ds = "|".join(dcs)
    q(f'max(addc_replication_consecutive_failures{{{W},instance=~"{HQDC}",partner=~"(?i)({ds})"}} or '
      f'addc_replication_consecutive_failures{{{W},instance=~"{ds}",partner=~"(?i)({HQDC})"}} or vector(-1))', f)
    style(f, [(None, "#6b7280"), (0, G_OK), (1, G_BAD)])
    return f
el("reg L", "text", 330, 132, 300, 16, text="UK & EUROPE", color="#8ea6d8", size=10, align="left")
el("reg R", "text", 1150, 132, 300, 16, text="ASIA", color="#d9a46e", size=10, align="left")
el("reg B", "text", 80, 582, 600, 16, text="AFRICA  ·  SITES WITHOUT A DC", color="#cdb867", size=10, align="left")
LEFT = [("AS", "CABIAS · UK Ascot", "uk", ["as-dc001", "as-dc003"]), ("IO", "IOMART · hosting", "uk", ["io-dc001"]), ("CH", "CABICH · Switzerland", "eu", ["ch-dc2"])]
RIGHT = [("IN", "CABIIN · India", "asia", ["in-dc0001"]), ("PK", "CABIPK · Pakistan", "asia", ["pk-dc01", "pk-dc002"]), ("MY", "CABIMY · Malaysia", "asia", ["my-dc2"])]
BOTTOM = [("KE", "CABIKE · Kenya", "africa", ["ke-dc001"]), ("GH", "CABIGH · Ghana", "africa", ["gh-dc1"]), ("ZM", "CABIZM · Zambia", "africa", ["zm-dc1"]),
          ("UG", "CABIUG · Uganda", "africa", []), ("CN", "CABICN · China", "asia", []), ("NL", "CABINL · Netherlands", "eu", [])]
ys = [150, 270, 390]
for j, (k, t, r, dcs) in enumerate(LEFT):
    b = site(k, t, r, 330, ys[j], 300, 104, dcs)
    b["connections"] = [line("site HQ", 1, 0, -1, 0.45 - 0.45 * j, field=link_field(k, dcs))]
for j, (k, t, r, dcs) in enumerate(RIGHT):
    b = site(k, t, r, 1150, ys[j], 300, 104, dcs)
    b["connections"] = [line("site HQ", -1, 0, 1, 0.45 - 0.45 * j, field=link_field(k, dcs))]
for i, (k, t, r, dcs) in enumerate(BOTTOM):
    b = site(k, t, r, 80 + i * 275, 600, 255, 76, dcs)
    b["connections"] = [line("site HQ", 0, 1, -0.75 + 0.3 * i, -1, field=link_field(k, dcs), dash=not dcs, both=bool(dcs), width=4 if dcs else 2)]

# ---------------- legend ----------------
lx, ly = 22, 696
el("lg", "text", lx, ly, 70, 18, text="DC status:", color="#8e95a3", size=11, align="left")
for i, (t, c) in enumerate([("OK", OKC), ("stale", WARN), ("replication failing", BAD), ("down", DOWN), ("no data", GREY)]):
    x = lx + 76 + i * 150
    el(f"lg{i}", "rectangle", x, ly + 2, 14, 14, bg=c, radius=7); el(f"lgt{i}", "text", x + 20, ly, 125, 18, text=t, color="#aab0ba", size=11, align="left")
el("lg note", "text", lx + 840, ly, 900, 18, align="left", color="#8e95a3", size=11,
   text="Lines: replication between the site and HQ (green OK, red failing, grey no data; thin = no DC).  Click a DC for its detail.")

panel = {"id": 1, "type": "canvas", "title": "Active Directory - live map", "datasource": DS,
    "description": "CABI AD sites and domain controllers, coloured by DC health and replication to the HQ hub.",
    "gridPos": {"x": 0, "y": 0, "w": 24, "h": 25}, "targets": targets,
    "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": OKC, "value": None}]},
                                 "decimals": 0, "noValue": "-"}, "overrides": overrides},
    "options": {"inlineEditing": False, "showAdvancedTypes": True, "panZoom": True, "infinitePan": False,
                "tooltip": {"mode": "element", "disableForOneClick": False},
                "root": {"type": "frame", "name": "root", "elements": elements, "background": {"color": {"fixed": "transparent"}},
                         "border": {"color": {"fixed": "transparent"}}, "constraint": {"horizontal": "left", "vertical": "top"}, "placement": {}}}}
dash = {"title": "Active Directory Map", "uid": "cabi-ad-map", "tags": ["active-directory", "map", "cabi"],
    "description": "Live diagram of AD sites, domain controllers and replication.", "timezone": "browser",
    "editable": True, "graphTooltip": 0, "refresh": "5m", "time": {"from": "now-1h", "to": "now"}, "schemaVersion": 39, "version": 1,
    "links": [{"title": "Domain Controllers", "type": "link", "url": ADD, "icon": "dashboard", "targetBlank": False, "tags": [], "asDropdown": False, "includeVars": False, "keepTime": False, "tooltip": ""},
              {"title": "Failed logins", "type": "link", "url": "/d/cabi-failed-logins", "icon": "dashboard", "targetBlank": False, "tags": [], "asDropdown": False, "includeVars": False, "keepTime": False, "tooltip": ""}],
    "templating": {"list": [{"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus",
                             "current": {"text": "Prometheus", "value": "Prometheus"}, "hide": 2, "refresh": 1, "regex": "", "options": []}]},
    "annotations": {"list": []}, "panels": [panel]}
open(OUT, "w").write(json.dumps(dash, indent=2, ensure_ascii=False))
print("elements", len(elements), "queries", len(targets), "->", OUT)

#!/usr/bin/env python3
"""iOmart Map - Grafana Canvas (uid cabi-iomart-map): HQ/Silwood FortiGates -> IPsec -> iOmart edge gateway -> vApps -> VMs,
with live status, plus quota tiles. Reads the current VM / vApp / edge / tunnel list from Prometheus when it runs (vcd-metrics.py data),
so re-run it after VMs are added or removed:
   python3 build_iomart_map.py                 # reads ~/.config/cabi/grafana.env (GRAFANA_TOKEN), writes iomart-map-dashboard.json
   python3 build_iomart_map.py --demo          # sample data, no Grafana needed (layout check)
   ~/scripts/import-dashboard.sh iomart-map-dashboard.json "4. Servers, network & backups"
"""
import json, os, sys, urllib.parse, urllib.request, ssl
GRAFANA = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/")
PROM_UID = os.environ.get("PROM_UID", "PBFA97CFB590B2093")
OUT = os.environ.get("OUT", "iomart-map-dashboard.json")
DS = {"type": "prometheus", "uid": "${datasource}"}
J, FG = 'job="vcd"', 'job="fortigate"'
GREEN, ORANGE, RED, GREY, DARK = "green", "orange", "red", "#5a5f6a", "#3a4252"
DASH = "/d/cabi-iomart-vcd"

# ---------------- read the estate from Prometheus ----------------
def token():
    f = os.path.expanduser("~/.config/cabi/grafana.env")
    if os.path.exists(f):
        for l in open(f):
            if l.strip().startswith("GRAFANA_TOKEN="): return l.split("=", 1)[1].strip().strip('"')
    return os.environ.get("GRAFANA_TOKEN", "")
def prom(expr):
    url = f"{GRAFANA}/api/datasources/proxy/uid/{PROM_UID}/api/v1/query?" + urllib.parse.urlencode({"query": expr})
    req = urllib.request.Request(url, headers={"Authorization": "Bearer " + token()})
    ctx = ssl.create_default_context()
    if os.environ.get("INSECURE") == "1": ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    with urllib.request.urlopen(req, context=ctx, timeout=30) as r:
        return [x["metric"] for x in json.load(r)["data"]["result"]]
if "--demo" in sys.argv:
    VMS = [{"vm": v, "vapp": a, "ip": ip, "os": o} for v, a, ip, o in [
        ("IO-CKAN1", "IO-CKAN1", "172.20.0.23", "Ubuntu"), ("CABISTORE", "Misc", "172.20.0.20", "Windows"), ("IO-BIGW1", "Misc", "172.20.0.21", "Windows"),
        ("IO-AB1", "Misc", "172.25.0.22", "Windows"), ("IO-IMAGE", "Misc", "172.20.0.18", "Windows"), ("CABIML9", "ML", "172.20.0.17", "RHEL 9"),
        ("CABIML7", "ML", "172.20.0.15", "RHEL 9"), ("CABIML8", "ML", "172.20.0.16", "RHEL 9"), ("CABILB1", "Web", "172.25.0.6", "AlmaLinux"),
        ("CABIWEB1", "Web", "172.20.0.10", "Windows"), ("CABIWEB2", "Web", "172.20.0.11", "Windows"), ("SQL1", "SQL", "172.20.0.30", "Windows"),
        ("SQL2", "SQL", "172.20.0.31", "Windows"), ("DC1", "AD", "172.20.0.5", "Windows"), ("DC2", "AD", "172.20.0.6", "Windows")]]
    EDGES = [{"edge": "robin0y9-EDGE", "vdc": "robin0y9-VDC"}]
    TUNNELS = [{"edge": "robin0y9-EDGE", "tunnel": "CABI-HQ", "remote": "86.12.136.196"}, {"edge": "robin0y9-EDGE", "tunnel": "CABI-Silwood", "remote": "1.2.3.4"}]
    VDC, ORG = "robin0y9-VDC", "robin0y9"
else:
    if not token(): sys.exit("No GRAFANA_TOKEN in ~/.config/cabi/grafana.env")
    VMS = prom('max by (vm, vapp, ip, os) (vcd_vm_info{%s})' % J)
    EDGES = prom('max by (edge, vdc) (vcd_edge_info{%s})' % J)
    TUNNELS = prom('max by (edge, tunnel, remote) (vcd_ipsec_enabled{%s})' % J)
    v = prom('max by (vdc, org) (vcd_vdc_info{%s})' % J)
    VDC, ORG = (v[0].get("vdc", "VDC"), v[0].get("org", "")) if v else ("VDC", "")
    if not VMS: sys.exit("No vcd_vm_info in Prometheus yet - has the VCD collector run? (kubectl -n monitoring get jobs | grep vcd)")
# group VMs by vApp (bigger vApps first so columns balance)
VAPPS = {}
for v in VMS: VAPPS.setdefault(v.get("vapp") or "(no vApp)", []).append(v)
for a in VAPPS: VAPPS[a].sort(key=lambda v: v["vm"])
ORDER = sorted(VAPPS, key=lambda a: (-len(VAPPS[a]), a))
print("VMs", len(VMS), "vApps", len(VAPPS), "edges", len(EDGES), "tunnels", len(TUNNELS))

# ---------------- canvas helpers (same as the Network Map) ----------------
targets, overrides, elements = [], [], []
ref = iter([chr(65 + i) for i in range(26)] + [a + b for a in "ABCD" for b in "ABCDEFGHIJKLMNOPQRSTUVWXYZ"])
def q(expr, legend):
    targets.append({"datasource": DS, "expr": expr, "legendFormat": legend, "refId": next(ref), "instant": True, "range": False})
def style(field, steps=None, mappings=None, unit=None, decimals=0, links=None, regex=False):
    props = [{"id": "color", "value": {"mode": "thresholds"}}]
    if steps: props.append({"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": c, "value": v} for v, c in steps]}})
    if mappings: props.append({"id": "mappings", "value": mappings})
    if unit: props.append({"id": "unit", "value": unit})
    if decimals is not None: props.append({"id": "decimals", "value": decimals})
    if links: props.append({"id": "links", "value": [{"title": t, "url": u, "targetBlank": False} for t, u in links]})
    overrides.append({"matcher": {"id": "byRegexp" if regex else "byName", "options": field}, "properties": props})
def el(name, typ, x, y, w, h, text=None, field=None, bg=None, bgfield=None, color="#ffffff", size=13, border=None, radius=6, conns=None, align="center"):
    cfg = {"align": align, "valign": "middle", "color": {"fixed": color}, "size": size,
           "text": {"mode": "field", "field": field, "fixed": ""} if field else {"mode": "fixed", "fixed": text or ""}}
    e = {"type": typ, "name": name, "config": cfg,
         "background": {"color": {"field": bgfield, "fixed": bg or "transparent"}} if bgfield else {"color": {"fixed": bg or "transparent"}},
         "border": {"color": {"fixed": border or "transparent"}, "width": 1 if border else 0, "radius": radius},
         "constraint": {"horizontal": "left", "vertical": "top"}, "placement": {"left": x, "top": y, "width": w, "height": h}}
    if conns: e["connections"] = conns
    elements.append(e); return e
def line(to, sx, sy, tx, ty, field=None, width=2):
    c = {"source": {"x": sx, "y": sy}, "target": {"x": tx, "y": ty}, "targetName": to, "path": "straight",
         "color": {"fixed": "#8e95a3"}, "size": {"fixed": width, "min": 1, "max": 10}}
    if field: c["color"]["field"] = field
    return c
def short(s, n): return s if len(s) <= n else s[:n - 1] + "…"

# ---------------- queries (all VMs in one query each) ----------------
q('max by (vm) (vcd_vm_powered_on{%s})' % J, "{{vm}} pw")
q('max by (vm) (vcd_vm_metric{%s,metric="cpu.usage.average"})' % J, "{{vm}} cpu")
q('max by (vm) (vcd_vm_metric{%s,metric="mem.usage.average"})' % J, "{{vm}} mem")
q('min by (vapp) (vcd_vm_powered_on{%s})' % J, "{{vapp}} vapp")
style(".* pw$", regex=True, steps=[(None, RED), (1, "#2e7d4f")], links=[("iOmart Cloud Director dashboard", DASH)])
style(".* cpu$", regex=True, steps=[(None, "#2f6b3a"), (75, "#8a6d1a"), (90, "#8e2b2b")], unit="percent")
style(".* mem$", regex=True, steps=[(None, "#2f6b3a"), (80, "#8a6d1a"), (95, "#8e2b2b")], unit="percent")
style(".* vapp$", regex=True, steps=[(None, ORANGE), (1, "#24406b")],
      mappings=[{"type": "value", "options": {"0": {"text": "some VMs off", "index": 0}, "1": {"text": "all on", "index": 1}}}])

W = 1800
# ---------------- top: CABI sites -> tunnels -> iOmart edge ----------------
el("title", "text", 10, 4, 900, 26, text="iOmart  ·  VMware Cloud Director  ·  %s" % (ORG or VDC), color="#c9a8ff", size=17, align="left")
el("sites lbl", "text", 60, 30, 560, 16, text="CABI FortiGates                                  their end of the iOmart VPN", color="#8e95a3", size=10, align="left")
for key, site, y in [("HQ", "HQ", 50), ("SIL", "Silwood", 104)]:
    f = key + " fg"
    q('max(fortigate_up{%s,site="%s"}) or vector(0)' % (FG, site), f)
    style(f, steps=[(None, RED), (1, GREEN)], mappings=[{"type": "value", "options": {"1": {"text": "%s FortiGate" % site, "index": 0},
                                                                                       "0": {"text": "%s FortiGate - NO DATA" % site, "index": 1}}}],
          links=[("Network Map", "/d/cabi-network-map")])
    t = key + " fgvpn"
    q('max(fortigate_ipsec_tunnel_up{%s,site="%s",tunnel="VPN iOmart NSX"}) or vector(-1)' % (FG, site), t)
    style(t, steps=[(None, GREY), (0, RED), (1, GREEN)], mappings=[{"type": "value", "options": {"1": {"text": "VPN up", "index": 0},
                                                                                                   "0": {"text": "VPN DOWN", "index": 1}, "-1": {"text": "no VPN data", "index": 2}}}])
    el(key + " fgvpn", "rectangle", 430, y + 6, 150, 24, field=t, bgfield=t, size=11, radius=4,
       conns=[line("EDGE 0", 1, 0, -1, 0.3 if key == "HQ" else -0.3, field=t, width=3)])
    el(key + " FG", "rectangle", 60, y, 250, 36, field=f, bgfield=f, size=13, conns=[line(key + " fgvpn", 1, 0, -1, 0, field=t, width=3)])
EX, EY, EW = 760, 66, 330
edge_names = [e.get("edge", "") for e in EDGES] or ["(no edge gateway data)"]
for i, e in enumerate(edge_names):
    f = "edge %d" % i
    q('max(vcd_edge_up{%s,edge="%s"})' % (J, e), f)
    style(f, steps=[(None, RED), (1, GREEN)], mappings=[{"type": "value", "options": {"1": {"text": "Edge %s - healthy" % e, "index": 0},
                                                                                       "0": {"text": "Edge %s - NOT READY" % e, "index": 1}}}], links=[("iOmart dashboard", DASH)])
    el("EDGE %d" % i, "rectangle", EX, EY + i * 50, EW, 40, field=f, bg=GREY, bgfield=f, size=13, border="#9a86d6")
# iOmart-side tunnel tiles to the right of the edge
TX = EX + EW + 40
el("tun lbl", "text", TX, 34, 400, 18, text="IPsec tunnels (iOmart end)", color="#c7cbd3", size=11, align="left")
for i, t in enumerate(TUNNELS[:8]):
    f = "tun %d" % i
    q('max(vcd_ipsec_tunnel_up{%s,edge="%s",tunnel="%s"}) or vector(-1)' % (J, t.get("edge", ""), t.get("tunnel", "")), f)
    nm = short("%s  →  %s" % (t.get("tunnel", ""), t.get("remote", "")), 46)
    style(f, steps=[(None, GREY), (0, RED), (1, GREEN)], mappings=[{"type": "value", "options": {"1": {"text": nm, "index": 0},
                                                                                                   "0": {"text": nm + "  DOWN", "index": 1}, "-1": {"text": nm + "  (no status)", "index": 2}}}])
    el("TUN %d" % i, "rectangle", TX + (i % 2) * 330, 54 + (i // 2) * 28, 320, 24, field=f, bg=GREY, bgfield=f, size=11, radius=4)
edge0 = next(x for x in elements if x["name"] == "EDGE 0")
edge0["connections"] = []

# ---------------- lane: vApps and VMs ----------------
LY = 160
COLW, GAP, TH = 280, 12, 66
cols = max(1, min(len(ORDER), (W - 20 + GAP) // (COLW + GAP)))
# pack vApps into columns, tallest first, always into the shortest column
colh, colitems = [0] * cols, [[] for _ in range(cols)]
for a in ORDER:
    c = colh.index(min(colh)); colitems[c].append(a); colh[c] += 34 + len(VAPPS[a]) * (TH + 6) + 16
LH = max(colh) + 50
el("lane", "rectangle", 10, LY, W - 20, LH, bg="rgba(150,110,230,0.05)", border="#4d3f6b", radius=10)
el("lane title", "text", 22, LY + 6, 900, 22, text="%s   (green = powered on, red = off;  CPU %% · memory %% now;  IP and OS underneath)" % VDC,
   color="#c9a8ff", size=13, align="left")
edge0["connections"].append(line("lane", 0, -1, 0, 1, field="edge 0", width=3))
for c, items in enumerate(colitems):
    x, y = 22 + c * (COLW + GAP), LY + 36
    for a in items:
        el("vapp " + a, "rectangle", x, y, COLW, 26, text="vApp  " + short(a, 28), bg="#24406b", bgfield=a + " vapp", size=12, radius=4, align="left")
        y += 30
        for v in VAPPS[a]:
            n = v["vm"]
            el(n, "rectangle", x + 8, y, COLW - 8, 22, text=short(n, 30), bg=GREY, bgfield=n + " pw", size=12, radius=3)
            half = (COLW - 8 - 4) // 2
            el(n + " cpu", "metric-value", x + 8, y + 24, half, 18, field=n + " cpu", bgfield=n + " cpu", size=10, radius=3)
            el(n + " mem", "metric-value", x + 12 + half, y + 24, half, 18, field=n + " mem", bgfield=n + " mem", size=10, radius=3)
            el(n + " sub", "text", x + 8, y + 44, COLW - 8, 16, text=short("%s · %s" % (v.get("ip", ""), v.get("os", "").replace("Microsoft ", "").replace(" (64-bit)", "")), 44),
               color="#8e95a3", size=9)
            y += TH + 6
        y += 16

# ---------------- bottom: quota and health tiles ----------------
BY = LY + LH + 14
tiles = [("VMs running", 'sum(vcd_vm_powered_on{%s})' % J, None, [(None, DARK)], 0),
         ("of", 'count(vcd_vm_powered_on{%s})' % J, None, [(None, DARK)], 0),
         ("Storage used", '100 * max(vcd_vdc_storage_used_mb{%s}) / max(vcd_vdc_storage_limit_mb{%s} > 0)' % (J, J), "percent", [(None, "#2f6b3a"), (75, "#8a6d1a"), (85, "#8e2b2b")], 0),
         ("of quota", 'max(vcd_vdc_storage_limit_mb{%s}) * 1048576' % J, "bytes", [(None, DARK)], 1),
         ("CPU in use", 'max(vcd_vdc_cpu_used_mhz{%s}) * 1e6' % J, "hertz", [(None, DARK)], 0),
         ("Memory in use", 'max(vcd_vdc_memory_used_mb{%s}) * 1048576' % J, "bytes", [(None, DARK)], 0),
         ("Failed tasks 24h", 'max(vcd_tasks_failed_24h{%s})' % J, None, [(None, "#2f6b3a"), (1, "#8a6d1a")], 0),
         ("Data last read", 'time() - max(vcd_collector_last_run_timestamp{%s})' % J, "s", [(None, "#2f6b3a"), (900, "#8a6d1a"), (1800, "#8e2b2b")], 0)]
x = 22
for label, expr, unit, st, dec in tiles:
    key = "kpi " + label
    q(expr, key)
    style(key, steps=st, unit=unit, decimals=dec, links=[("iOmart dashboard", DASH)])
    lw = 7 * len(label) + 10
    el("lbl " + key, "text", x, BY, lw, 24, text=label, color="#c7cbd3", size=11, align="left")
    el(key, "metric-value", x + lw, BY, 90, 24, field=key, bgfield=key, size=12, radius=4)
    x += lw + 90 + (6 if label in ("VMs running", "Storage used") else 26)
el("note", "text", 22, BY + 30, W - 40, 18, text="Read from iOmart Cloud Director every 5 minutes (read-only API token). Click a VM for the full iOmart dashboard. "
   "New or removed VMs: re-run build_iomart_map.py and re-import.", color="#8e95a3", size=10, align="left")
H = BY + 54

panel = {"id": 1, "type": "canvas", "title": "iOmart - live map", "datasource": DS,
    "description": "CABI FortiGates, the IPsec tunnels to iOmart, the iOmart edge gateway, and every vApp and VM in the VDC with live status.",
    "gridPos": {"x": 0, "y": 0, "w": 24, "h": max(16, round(H / 28))}, "targets": targets,
    "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": GREEN, "value": None}]},
                                 "mappings": [], "decimals": 0, "noValue": "-"}, "overrides": overrides},
    "options": {"inlineEditing": False, "showAdvancedTypes": True, "panZoom": True, "infinitePan": False,
                "tooltip": {"mode": "element", "disableForOneClick": False},
                "root": {"type": "frame", "name": "root", "elements": elements, "background": {"color": {"fixed": "transparent"}},
                         "border": {"color": {"fixed": "transparent"}}, "constraint": {"horizontal": "left", "vertical": "top"}, "placement": {}}}}
dash = {"title": "iOmart Map", "uid": "cabi-iomart-map", "tags": ["iomart", "vcd", "vmware", "map", "cabi"],
    "description": "Live diagram of the iOmart Cloud Director estate: tunnels, edge gateway, vApps and VMs.", "timezone": "browser", "editable": True,
    "graphTooltip": 0, "refresh": "1m", "time": {"from": "now-1h", "to": "now"}, "schemaVersion": 39, "version": 1,
    "links": [{"title": "CABI dashboards", "type": "dashboards", "tags": ["cabi"], "asDropdown": True, "keepTime": True, "includeVars": False,
               "targetBlank": False, "icon": "external link", "tooltip": "", "url": ""},
              {"title": "iOmart Cloud Director", "type": "link", "url": DASH, "icon": "dashboard", "targetBlank": False, "tooltip": "", "tags": [], "asDropdown": False}],
    "templating": {"list": [{"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus",
                             "current": {"text": "Prometheus", "value": "Prometheus"}, "hide": 2, "refresh": 1, "regex": "", "options": []}]},
    "annotations": {"list": []}, "panels": [panel]}
names = [e["name"] for e in elements]
dup = sorted({n for n in names if names.count(n) > 1})
if dup: sys.exit("duplicate element names (a VM named like a vApp?): %s" % dup)
open(OUT, "w").write(json.dumps(dash, indent=2))
print("wrote", OUT, "elements", len(elements), "queries", len(targets), "canvas height", H)

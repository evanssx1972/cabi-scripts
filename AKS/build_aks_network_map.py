#!/usr/bin/env python3
"""AKS Network Map - Grafana Canvas (uid cabi-aks-network-map), from aks-network-metrics.sh (job="aks-network").
Internet -> public IPs -> Azure load balancer -> ingress controller -> namespaces (hosts, pods, network policies);
CABI HQ -> FortiGate tunnel -> Azure VPN connection -> VNet; VNets with their subnets (IP use, NSG and rules open to
the internet, node pools + nodes ready, private endpoints), peerings, and the cluster's network settings.
Reads the current layout from Prometheus when it runs, so re-run after network changes:
   python3 build_aks_network_map.py                  # uses ~/.config/cabi/grafana.env (GRAFANA_TOKEN)
   python3 build_aks_network_map.py --demo FILE      # layout from a saved  aks-network-metrics.sh --dry-run  output
   ~/scripts/import-dashboard.sh aks-network-map-dashboard.json "<AKS folder>"
"""
import json, os, re, ssl, sys, urllib.parse, urllib.request
GRAFANA = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/")
PROM_UID = os.environ.get("PROM_UID", "PBFA97CFB590B2093")
OUT = os.environ.get("OUT", "aks-network-map-dashboard.json")
DS = {"type": "prometheus", "uid": "${datasource}"}
J = 'job="aks-network"'
GREEN, ORANGE, RED, GREY, DARK, BLUE = "green", "orange", "red", "#5a5f6a", "#3a4252", "#24406b"
LINKS = [("AKS Health", "/d/cabi-aks-health"), ("AKS Performance", "/d/cabi-aks-perf")]

# ---------------- read the current topology ----------------
def parse(text):
    out = []
    for line in text.splitlines():
        m = re.match(r'^([a-zA-Z_:][\w:]*)(\{(.*)\})?\s+(\S+)$', line.strip())
        if not m: continue
        labels = dict(re.findall(r'(\w+)="((?:[^"\\]|\\.)*)"', m.group(3) or ""))
        out.append((m.group(1), labels, float(m.group(4))))
    return out
if "--demo" in sys.argv:
    SERIES = parse(open(sys.argv[sys.argv.index("--demo") + 1]).read())
else:
    tok = ""
    f = os.path.expanduser("~/.config/cabi/grafana.env")
    if os.path.exists(f):
        for l in open(f):
            if l.strip().startswith("GRAFANA_TOKEN="): tok = l.split("=", 1)[1].strip().strip('"')
    tok = tok or os.environ.get("GRAFANA_TOKEN", "")
    if not tok: sys.exit("No GRAFANA_TOKEN in ~/.config/cabi/grafana.env")
    url = f"{GRAFANA}/api/datasources/proxy/uid/{PROM_UID}/api/v1/query?" + urllib.parse.urlencode({"query": '{__name__=~"aksnet_.*",%s}' % J})
    ctx = ssl.create_default_context()
    if os.environ.get("INSECURE") == "1": ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    with urllib.request.urlopen(urllib.request.Request(url, headers={"Authorization": "Bearer " + tok}), context=ctx, timeout=30) as r:
        SERIES = [(x["metric"].pop("__name__"), x["metric"], float(x["value"][1])) for x in json.load(r)["data"]["result"]]
    if not SERIES: sys.exit('No aksnet_* data in Prometheus yet - run ~/scripts/aks-network-metrics.sh first')
def S(name, **flt): return [l for n, l, v in SERIES if n == name and all(l.get(k) == v for k, v in flt.items())]
CL = (S("aksnet_cluster_info") or [{}])[0]
VNETS = S("aksnet_vnet_info"); SUBNETS = S("aksnet_subnet_info"); POOLS = S("aksnet_nodepool_info")
PES = S("aksnet_private_endpoint_info"); PEER = S("aksnet_peering_info"); VPN = S("aksnet_vpn_connection_info")
PIPS = S("aksnet_public_ip_info"); LBS = S("aksnet_lb_info"); K8SLB = S("aksnet_k8s_lb_service")
NS = sorted({l["namespace"] for l in S("aksnet_namespace_pods")} | {l["namespace"] for l in S("aksnet_namespace_ingress_hosts")})
NS_ING = {l["namespace"] for l in S("aksnet_namespace_ingress_hosts")}
SYSTEM_NS = re.compile(r"^(kube-.*|gatekeeper-system|calico-system|tigera-operator|app-routing-system|aks-.*|dataprotection-.*|cert-manager)$")
print(f"VNets {len(VNETS)} subnets {len(SUBNETS)} pools {len(POOLS)} private endpoints {len(PES)} peerings {len(PEER)} "
      f"VPN {len(VPN)} public IPs {len(PIPS)} LBs {len(LBS)} LB services {len(K8SLB)} namespaces {len(NS)}")

# ---------------- canvas helpers ----------------
targets, overrides, elements = [], [], []
ref = iter([chr(65 + i) for i in range(26)] + [a + b for a in "ABCDEFG" for b in "ABCDEFGHIJKLMNOPQRSTUVWXYZ"])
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
def el(name, typ, x, y, w, h, text=None, field=None, bg=None, bgfield=None, color="#ffffff", size=12, border=None, radius=5, conns=None, align="center"):
    cfg = {"align": align, "valign": "middle", "color": {"fixed": color}, "size": round(size * 1.1),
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
def short(s, n): s = str(s); return s if len(s) <= n else s[:n - 1] + "…"
def txt(name, x, y, w, t, size=10, color="#8e95a3", h=15, align="left"):
    if not str(t).strip(): return None
    return el(name, "text", x, y, w, h, text=t, color=color, size=size, align=align)
UP = lambda ok, bad: [{"type": "value", "options": {"1": {"text": ok, "index": 0}, "0": {"text": bad, "index": 1}}}]

# one query per metric family (legend = key fields)
q('max by (pool) (aksnet_nodepool_ready{%s})' % J, "pool {{pool}} ready")
q('max by (pool) (aksnet_nodepool_nodes{%s})' % J, "pool {{pool}} nodes")
q('max by (pool) (aksnet_nodepool_ready{%s}) / max by (pool) (aksnet_nodepool_nodes{%s} > 0)' % (J, J), "pool {{pool}} ok")
q('100 * max by (vnet, subnet) (aksnet_subnet_ips_used{%s}) / max by (vnet, subnet) (aksnet_subnet_ips_total{%s} > 0)' % (J, J), "sub {{vnet}}/{{subnet}} ip")
q('max by (nsg) (aksnet_nsg_internet_inbound_rules{%s})' % J, "nsg {{nsg}} open")
q('max by (name) (aksnet_private_endpoint_approved{%s})' % J, "pe {{name}}")
q('max by (vnet, peering) (aksnet_peering_connected{%s})' % J, "peer {{vnet}}/{{peering}}")
q('max by (connection) (aksnet_vpn_connected{%s})' % J, "vpn {{connection}}")
q('sum by (connection) (rate(aksnet_vpn_ingress_bytes_total{%s}[30m]) + rate(aksnet_vpn_egress_bytes_total{%s}[30m])) * 8' % (J, J), "vpn {{connection}} bps")
q('max by (namespace, service) (aksnet_k8s_lb_service{%s})' % J, "lbsvc {{namespace}}/{{service}}")
q('max by (namespace) (aksnet_namespace_pods_not_ready{%s})' % J, "ns {{namespace}} bad")
q('max by (namespace) (aksnet_namespace_pods{%s})' % J, "ns {{namespace}} pods")
q('max by (namespace) (aksnet_namespace_ingress_hosts{%s}) or (max by (namespace) (aksnet_namespace_pods{%s}) * 0)' % (J, J), "ns {{namespace}} hosts")
style("^pool .* ok$", regex=True, steps=[(None, RED), (0.01, ORANGE), (1, "#2e7d4f")], links=LINKS)
style("^pool .* (ready|nodes)$", regex=True, steps=[(None, DARK)])
style("^sub .* ip$", regex=True, steps=[(None, "#2f6b3a"), (70, "#8a6d1a"), (85, "#8e2b2b")], unit="percent")
style("^nsg .* open$", regex=True, steps=[(None, "#2f6b3a"), (1, "#8a6d1a")],
      mappings=[{"type": "value", "options": {"0": {"text": "nothing open to the internet", "index": 0}}},
                {"type": "range", "options": {"from": 1, "to": 999, "result": {"text": "rules open to the internet", "index": 1}}}])
style("^pe .*", regex=True, steps=[(None, ORANGE), (1, "#2e7d4f")])
style("^peer .*", regex=True, steps=[(None, RED), (1, "#2e7d4f")])
style("^vpn [^ ]*$", regex=True, steps=[(None, RED), (1, "#2e7d4f")])
style("^vpn .* bps$", regex=True, steps=[(None, DARK)], unit="bps", decimals=1)
style("^lbsvc .*", regex=True, steps=[(None, RED), (1, "#2e7d4f")])
style("^ns .* bad$", regex=True, steps=[(None, "#2f6b3a"), (1, "#8a6d1a"), (3, "#8e2b2b")],
      mappings=[{"type": "value", "options": {"0": {"text": "all pods ready", "index": 0}}}], unit="suffix: not ready")
style("^ns .* hosts$", regex=True, steps=[(None, DARK)], unit="suffix: hosts")
style("^ns .* pods$", regex=True, steps=[(None, DARK)], unit="suffix: pods")

W = 1500   # design width - narrower = Grafana draws everything bigger
el("title", "text", 10, 2, 1100, 26, text="AKS network  ·  %s  ·  %s  ·  Kubernetes %s" % (CL.get("cluster", "AKS"), CL.get("location", ""), CL.get("k8s_version", "")),
   color="#c39bff", size=17, align="left")

# ---------------- left: internet + HQ ----------------
el("Internet", "ellipse", 20, 50, 170, 56, text="Internet / users", bg="#2b3040", border="#8e95a3", size=13)
# ---------------- column B: public IPs + VPN connections ----------------
BX, BW = 220, 230
txt("pip hdr", BX, 34, BW, "Public IPs (cluster + node resource groups)", 10, "#c7cbd3")
y = 52; internet_conns = []
for i, p in enumerate(PIPS[:10]):
    nm = "PIP %d" % i
    el(nm, "rectangle", BX, y, BW, 24, text=short("%s  %s" % (p.get("ip", "") or "(unassigned)", p.get("name", "")), 34), bg=BLUE if p.get("ip") else GREY, size=10, radius=3)
    txt(nm + " sub", BX, y + 25, BW, short("on %s %s" % (p.get("attached_type", "") or "nothing", p.get("attached_to", "")), 40), 9)
    internet_conns.append(line(nm, 0.5, -0.6 if i else 0, -1, 0, width=1)); y += 44
elements[[e["name"] for e in elements].index("Internet")]["connections"] = internet_conns
pip_bottom = y
LX, LW = 480, 1000
# ---------------- top: traffic path inside AKS ----------------
ky = 40
el("AKS lane", "rectangle", LX, ky, LW, 30, bg="rgba(80,120,200,0.06)", border="#3d4a63", radius=10)  # resized below
txt("AKS t", LX + 12, ky + 6, LW - 20, "Inside the cluster:  Azure load balancer  →  LoadBalancer services (ingress controllers)  →  namespaces", 13, "#8ab4ff", h=20)
yy = ky + 34; lbx = LX + 12
for i, lb in enumerate(LBS[:3]):
    el("LB %d" % i, "rectangle", lbx, yy + i * 30, 220, 26, text=short("Azure LB %s (%s)" % (lb["lb"], lb.get("sku", "")), 34), bg=BLUE, size=10, radius=4,
       conns=[line("SVC 0", 1, 0, -1, 0, width=2)] if K8SLB else None)
    for pi, p in enumerate(PIPS[:10]):
        if p.get("attached_type") == "loadBalancers" and p.get("attached_to") == lb["lb"]:
            next(e for e in elements if e["name"] == "PIP %d" % pi).setdefault("connections", []).append(line("LB %d" % i, 1, 0, -1, 0, width=1))
sx = lbx + 240
for i, s in enumerate(K8SLB[:6]):
    f = "lbsvc %s/%s" % (s["namespace"], s["service"])
    style(f, mappings=UP(short("%s/%s  %s" % (s["namespace"], s["service"], s.get("ip", "")), 40), short("%s/%s  NO IP" % (s["namespace"], s["service"]), 40)))
    el("SVC %d" % i, "rectangle", sx, yy + i * 30, 300, 26, field=f, bg=GREY, bgfield=f, size=10, radius=4)
txt("svc sub", sx + 310, yy, LW - (sx - LX) - 320, "%d LoadBalancer service(s); ports: %s" % (len(K8SLB), short(", ".join(sorted({s.get("ports", "") for s in K8SLB})), 60)), 9, h=26)
yy += max(len(LBS[:3]), len(K8SLB[:6]), 1) * 30 + 10
# namespaces: app namespaces first (with ingress hosts), system namespaces in a compact row
apps = [n for n in NS if not SYSTEM_NS.match(n)]; sysns = [n for n in NS if SYSTEM_NS.match(n)]
txt("ns hdr", LX + 12, yy, 600, "Application namespaces  (hosts on ingresses · pods · not ready)", 10, "#c7cbd3"); yy += 16
NW, NG = 240, 8; per = (LW - 24 + NG) // (NW + NG)
for i, n in enumerate(apps):
    x = LX + 12 + (i % per) * (NW + NG); y0 = yy + (i // per) * 48
    el("NS " + n, "rectangle", x, y0, NW, 20, text=short(n, 30), bg=GREY, bgfield="ns %s bad" % n, size=10, radius=3)
    third = (NW - 4) // 3
    el("NS " + n + " h", "metric-value", x, y0 + 21, third, 18, field="ns %s hosts" % n, bgfield="ns %s hosts" % n, size=9, radius=3)
    el("NS " + n + " p", "metric-value", x + third + 2, y0 + 21, third, 18, field="ns %s pods" % n, bgfield="ns %s pods" % n, size=9, radius=3)
    el("NS " + n + " b", "metric-value", x + 2 * third + 4, y0 + 21, third, 18, field="ns %s bad" % n, bgfield="ns %s bad" % n, size=9, radius=3)
yy += ((len(apps) + per - 1) // per) * 48 + 4
if sysns:
    txt("sys hdr", LX + 12, yy, LW - 24, "System namespaces: " + ", ".join(sysns), 9, h=28); yy += 30
if K8SLB and apps:
    next(e for e in elements if e["name"] == "SVC 0").setdefault("connections", []).append(line("NS " + apps[0], 0, -1, 0, 1, width=1))
aks_lane = next(e for e in elements if e["name"] == "AKS lane"); aks_lane["placement"]["height"] = yy - ky + 6
bottom = yy + 12
ly = yy + 20   # VNets start below the cluster lane

# ---------------- centre: VNets and subnets ----------------
CG = 11; CW = (LW - 24 - 2 * CG) // 3      # subnet card width (3 per row)
lane_for_vpn = None; vnet_top = ly
for vi, v in enumerate(VNETS or [{"vnet": "(no VNet data)", "address_space": ""}]):
    vn = v["vnet"]; subs = [s for s in SUBNETS if s.get("vnet") == vn]
    # card heights
    cards = []
    for s in subs:
        pools = [p for p in POOLS if p.get("vnet") == vn and p.get("subnet") == s["subnet"]]
        pes = [p for p in PES if p.get("vnet") == vn and p.get("subnet") == s["subnet"]]
        h = 26 + 22 + (20 if s.get("nsg") else 0) + len(pools) * 24 + (16 + min(len(pes), 8) * 20 if pes else 0) + 10
        cards.append((s, pools, pes, h))
    rows = [cards[i:i + 3] for i in range(0, len(cards), 3)]
    lh = 34 + sum(max(c[3] for c in r) + CG for r in rows) + 8
    lane = "VNET %d" % vi
    el(lane, "rectangle", LX, ly, LW, max(lh, 80), bg="rgba(130,90,200,0.06)", border="#53406e", radius=10)
    txt(lane + " t", LX + 12, ly + 6, LW - 20, "VNet  %s   %s   (resource group %s%s)" % (vn, v.get("address_space", ""), v.get("rg", ""),
        ", DNS " + v["dns"] if v.get("dns") else ""), 13, "#c39bff", h=20)
    if lane_for_vpn is None: lane_for_vpn = lane
    cy = ly + 34
    for r in rows:
        for ci, (s, pools, pes, h) in enumerate(r):
            x = LX + 12 + ci * (CW + CG); key = "%s/%s" % (vn, s["subnet"]); nm = "SUB " + key
            el(nm, "rectangle", x, cy, CW, h, bg="rgba(255,255,255,0.03)", border="#3d4a63", radius=6)
            el(nm + " h", "rectangle", x, cy, CW, 24, text=short("%s   %s" % (s["subnet"], s.get("prefix", "")), 44), bg="#2b3040", size=11, radius=6, align="left")
            yy = cy + 26
            txt(nm + " iplbl", x + 6, yy + 2, 70, "IPs in use", 9)
            el(nm + " ip", "metric-value", x + 70, yy, 60, 18, field="sub %s ip" % key, bgfield="sub %s ip" % key, size=10, radius=3)
            extra = ", ".join(t for t in [("route table " + s["route_table"]) if s.get("route_table") else "", ("NAT " + s["nat_gateway"]) if s.get("nat_gateway") else "",
                                          s.get("delegation", "")] if t)
            txt(nm + " ex", x + 136, yy + 2, CW - 140, short(extra or "", 40), 9); yy += 22
            if s.get("nsg"):
                f = "nsg %s open" % s["nsg"]
                txt(nm + " nsgl", x + 6, yy + 2, 140, short("NSG " + s["nsg"], 26), 9, "#c7cbd3")
                el(nm + " nsg", "metric-value", x + 150, yy, CW - 156, 18, field=f, bgfield=f, size=9, radius=3); yy += 20
            for p in pools:
                pk = "pool " + p["pool"]
                el(nm + " P " + p["pool"], "rectangle", x + 6, yy, CW - 112, 22, text=short("pool %s · %s · %s" % (p["pool"], p.get("mode", ""), p.get("vm_size", "").replace("Standard_", "")), 36),
                   bg=GREY, bgfield=pk + " ok", size=10, radius=3)
                el(nm + " PR " + p["pool"], "metric-value", x + CW - 104, yy, 44, 22, field=pk + " ready", bgfield=pk + " ready", size=10, radius=3)
                txt(nm + " PO " + p["pool"], x + CW - 58, yy + 3, 18, "of", 9, align="center")
                el(nm + " PN " + p["pool"], "metric-value", x + CW - 40, yy, 34, 22, field=pk + " nodes", bgfield=pk + " nodes", size=10, radius=3); yy += 24
            if pes:
                txt(nm + " pel", x + 6, yy, CW - 12, "Private endpoints (%d)" % len(pes), 9, "#c7cbd3"); yy += 16
                for p in pes[:8]:
                    el(nm + " PE " + p["name"], "rectangle", x + 6, yy, CW - 12, 18, text=short("%s → %s %s" % (p["name"], p.get("target", ""), p.get("group", "")), 46),
                       bg=GREY, bgfield="pe " + p["name"], size=9, radius=3); yy += 20
        cy += max(c[3] for c in r) + CG
    ly += max(lh, 80) + 14
q('max(fortigate_ipsec_tunnel_up{job="fortigate",site="HQ",tunnel=~".*Azure.*"}) or vector(-1)', "hq azure tunnel")
style("hq azure tunnel", steps=[(None, GREY), (0, RED), (1, "#2e7d4f")],
      mappings=[{"type": "value", "options": {"1": {"text": "CABI HQ - VPN up", "index": 0}, "0": {"text": "CABI HQ - VPN DOWN", "index": 1},
                                             "-1": {"text": "CABI HQ (no VPN data)", "index": 2}}}], links=[("Network Map", "/d/cabi-network-map")])
HQY = max(vnet_top, pip_bottom + 20)
el("HQ", "rectangle", 20, HQY + 18, 170, 44, field="hq azure tunnel", bg=GREY, bgfield="hq azure tunnel", size=12)
txt("HQ lbl", 20, HQY + 64, 170, "FortiGate end of the Azure tunnel", 9)

txt("vpn hdr", BX, HQY, BW, "Azure VPN connections", 10, "#c7cbd3")
y = HQY + 18; hq_conns = []
for i, v in enumerate(VPN[:4]):
    nm, f = "VPN %d" % i, "vpn " + v["connection"]
    style(f, steps=[(None, RED), (1, "#2e7d4f")], mappings=UP(short(v["connection"], 28) + "  connected", short(v["connection"], 24) + "  DOWN"))
    el(nm, "rectangle", BX, y, BW, 26, field=f, bg=GREY, bgfield=f, size=11, radius=4)
    el(nm + " bps", "metric-value", BX, y + 28, 110, 16, field=f + " bps", bgfield=f + " bps", size=9, radius=3)
    txt(nm + " sub", BX + 114, y + 28, BW - 114, short("gw %s -> %s" % (v.get("gateway", ""), v.get("peer", "")), 30), 9)
    hq_conns.append(line(nm, 1, 0, -1, 0, field=f, width=3)); y += 54
if not VPN: txt("vpn none", BX, HQY + 18, BW, "No VPN connections found in this subscription (the gateway may be in another one).", 9, h=30)
elements[[e["name"] for e in elements].index("HQ")]["connections"] = hq_conns

if lane_for_vpn:
    for c in elements[[e["name"] for e in elements].index("HQ")]["connections"]:
        vpn_el = next(e for e in elements if e["name"] == c["targetName"])
        vpn_el.setdefault("connections", []).append(line(lane_for_vpn, 1, 0, -1, -0.2, field=c["color"].get("field"), width=3))

# ---------------- right: cluster settings + peerings ----------------
BOT = max(ly, HQY + 100 + 54 * len(VPN[:4]))
RX, RW = 20, 450
el("CL", "rectangle", RX, BOT, RW, 24, text="Cluster network settings", bg="#2b3040", size=12, radius=5)
rows = [("Network plugin", " ".join(t for t in [CL.get("network_plugin", ""), CL.get("plugin_mode", ""), CL.get("dataplane", "")] if t)),
        ("Network policy", CL.get("network_policy", "")), ("Service CIDR", CL.get("service_cidr", "")), ("Pod CIDR", CL.get("pod_cidr", "") or "(Azure CNI - pods use the subnet)"),
        ("DNS service IP", CL.get("dns_ip", "")), ("Outbound", CL.get("outbound", "")), ("Load balancer", CL.get("lb_sku", "")),
        ("API server", ("private" if CL.get("private_api") == "true" else "public") + (", %s authorised IP ranges" % CL.get("authorized_ip_ranges") if CL.get("authorized_ip_ranges", "0") != "0" else ", open to all IPs")),
        ("API address", CL.get("api_fqdn", ""))]
y = BOT + 26
for i, (k, v) in enumerate(rows):
    txt("CL k%d" % i, RX + 4, y, 110, k, 10, "#8e95a3"); txt("CL v%d" % i, RX + 116, y, RW - 120, short(v, 52), 10, "#e0e0e0"); y += 17
q('max(aksnet_cluster_info{%s,private_api="false",authorized_ip_ranges="0"}) or vector(0)' % J, "api open")
style("api open", steps=[(None, "#2f6b3a"), (1, "#8e2b2b")], mappings=UP("API server open to the whole internet", "API server access is restricted"))
el("CL api", "metric-value", RX, y + 2, RW, 22, field="api open", bgfield="api open", size=10, radius=3); y += 32
y_cl = y
RX, RW = 490, 480; y = BOT
txt("peer hdr", RX, y, RW, "VNet peerings", 11, "#c7cbd3"); y += 18
for i, p in enumerate(PEER[:10]):
    f = "peer %s/%s" % (p["vnet"], p["peering"])
    style(f, mappings=UP(short("%s ↔ %s" % (p["vnet"], p.get("remote_vnet", "")), 36), short("%s ↔ %s  NOT CONNECTED" % (p["vnet"], p.get("remote_vnet", "")), 40)))
    el("PEER %d" % i, "rectangle", RX, y, RW, 24, field=f, bg=GREY, bgfield=f, size=10, radius=4)
    txt("PEER %d s" % i, RX, y + 25, RW, short("%s %s%s" % (p.get("remote_space", ""), "· gateway transit " if p.get("gateway_transit") == "true" else "",
                                                       "· uses remote gateway" if p.get("use_remote_gw") == "true" else ""), 44), 9)
    vi = next((k for k, v in enumerate(VNETS) if v["vnet"] == p["vnet"]), None)
    if vi is not None:
        next(e for e in elements if e["name"] == "VNET %d" % vi).setdefault("connections", []).append(line("PEER %d" % i, -0.3 + 0.2 * i, -1, 0, 1, field=f, width=2))
    y += 44
if not PEER: txt("peer none", RX, y, RW, "No peerings.", 9); y += 16
# NSG rules open to the internet (detail)
open_rules = S("aksnet_nsg_internet_rule")
y_peer = y
RX, RW = 990, 490; y = BOT
txt("nsg hdr", RX, y, RW, "NSG rules allowing inbound from the internet", 11, "#c7cbd3"); y += 18
for i, r in enumerate(open_rules[:10]):
    el("NSGR %d" % i, "rectangle", RX, y, RW, 18, text=short("%s · %s · ports %s" % (r["nsg"], r["rule"], r.get("ports", "")), 70), bg="#6b4a12", size=10, radius=3); y += 22
if not open_rules: txt("nsg none", RX, y, RW, "None.", 9); y += 16
y = max(y, y_cl, y_peer)

# ---------------- footer ----------------
fy = y + 12
q('time() - max(aksnet_collector_last_run_timestamp{%s})' % J, "age"); style("age", steps=[(None, "#2f6b3a"), (1800, "#8a6d1a"), (3600, "#8e2b2b")], unit="s")
txt("age lbl", 20, fy, 150, "Network data last read", 10, h=20)
el("age", "metric-value", 170, fy, 90, 20, field="age", bgfield="age", size=10, radius=3)
txt("note", 280, fy, 1200, "From the Azure API and the AKS API every 10 minutes (read-only, aks-network-metrics.sh). Boxes are drawn from the topology when the map was built - "
    "re-run build_aks_network_map.py after network changes. Green = healthy, amber = attention, red = down.", 9, h=20)
H = fy + 26

panel = {"id": 1, "type": "canvas", "title": "AKS - live network map", "datasource": DS,
    "description": "AKS networking: public IPs, load balancer, ingress, namespaces, VNets and subnets (IP use, NSGs, node pools, private endpoints), peerings and the VPN to HQ.",
    "gridPos": {"x": 0, "y": 0, "w": 24, "h": max(18, round(H / 23))}, "targets": targets,
    "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": GREEN, "value": None}]},
                                 "mappings": [], "decimals": 0, "noValue": "-"}, "overrides": overrides},
    "options": {"inlineEditing": False, "showAdvancedTypes": True, "panZoom": True, "infinitePan": False,
                "tooltip": {"mode": "element", "disableForOneClick": False},
                "root": {"type": "frame", "name": "root", "elements": elements, "background": {"color": {"fixed": "transparent"}},
                         "border": {"color": {"fixed": "transparent"}}, "constraint": {"horizontal": "left", "vertical": "top"}, "placement": {}}}}
dash = {"title": "AKS Network Map", "uid": "cabi-aks-network-map", "tags": ["aks", "azure", "network", "map", "cabi"],
    "description": "Live diagram of the AKS network: internet path, VNets/subnets, NSGs, node pools, private endpoints, peerings and the VPN to HQ.",
    "timezone": "browser", "editable": True, "graphTooltip": 0, "refresh": "1m", "time": {"from": "now-1h", "to": "now"}, "schemaVersion": 39, "version": 1,
    "links": [{"title": "CABI dashboards", "type": "dashboards", "tags": ["cabi"], "asDropdown": True, "keepTime": True, "includeVars": False,
               "targetBlank": False, "icon": "external link", "tooltip": "", "url": ""}] +
             [{"title": t, "type": "link", "url": u, "icon": "dashboard", "targetBlank": False, "tooltip": "", "tags": [], "asDropdown": False} for t, u in LINKS],
    "templating": {"list": [{"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus",
                             "current": {"text": "Prometheus", "value": "Prometheus"}, "hide": 2, "refresh": 1, "regex": "", "options": []}]},
    "annotations": {"list": []}, "panels": [panel]}
names = [e["name"] for e in elements]
dup = sorted({n for n in names if names.count(n) > 1})
if dup: sys.exit("duplicate element names: %s" % dup)
open(OUT, "w").write(json.dumps(dash, indent=2))
print("wrote", OUT, "elements", len(elements), "queries", len(targets), "canvas height", H)

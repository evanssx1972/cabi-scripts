"""Security Map - Grafana Canvas: CABI security tools placed where they sit in the network (cloud, edge, HQ, endpoints, SOC).
Box colour = worst firing alert for that tool (green none, orange warning, red critical; grey = not monitored).
Each box has one key number and the age of its data feed (Pushgateway push time). Click a box for its dashboard."""
import json, sys
DS = {"type": "prometheus", "uid": "${datasource}"}
OUT = sys.argv[1] if len(sys.argv) > 1 else "security-map-dashboard.json"
targets, overrides, elements = [], [], []
ref = iter([chr(65 + i) for i in range(26)] + [a + b for a in "ABCD" for b in "ABCDEFGHIJKLMNOPQRSTUVWXYZ"])
OKC, WARN, BAD, GREY, DARK = "#2f6b3a", "#8a6d1a", "#8e2b2b", "#3a4252", "#24406b"

def q(expr, legend):
    targets.append({"datasource": DS, "expr": expr, "legendFormat": legend, "refId": next(ref), "instant": True, "range": False})
def style(field, steps, mappings=None, unit=None, decimals=0, link=None):
    props = [{"id": "color", "value": {"mode": "thresholds"}},
             {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": c, "value": v} for v, c in steps]}}]
    if mappings: props.append({"id": "mappings", "value": mappings})
    if unit: props.append({"id": "unit", "value": unit})
    if decimals is not None: props.append({"id": "decimals", "value": decimals})
    if link: props.append({"id": "links", "value": [{"title": "Open " + link[0], "url": link[1], "targetBlank": False}]})
    overrides.append({"matcher": {"id": "byName", "options": field}, "properties": props})
def el(name, typ, x, y, w, h, text=None, field=None, bg=None, bgfield=None, color="#ffffff", size=13, border=None, radius=6, align="center", colorfield=None):
    cfg = {"align": align, "valign": "middle", "color": {"fixed": color, **({"field": colorfield} if colorfield else {})}, "size": size,
           "text": {"mode": "field", "field": field, "fixed": ""} if field else {"mode": "fixed", "fixed": text or ""}}
    e = {"type": typ, "name": name, "config": cfg,
         "background": {"color": {"field": bgfield, "fixed": bg or "transparent"}} if bgfield else {"color": {"fixed": bg or "transparent"}},
         "border": {"color": {"fixed": border or "transparent"}, "width": 1 if border else 0, "radius": radius},
         "constraint": {"horizontal": "left", "vertical": "top"}, "placement": {"left": x, "top": y, "width": w, "height": h}}
    elements.append(e); return e
def lane(key, title, x, y, w, h, tint, edge, tcol):
    el("lane " + key, "rectangle", x, y, w, h, bg="rgba(255,255,255,0.015)", border=edge, radius=12)
    el("title " + key, "text", x + 14, y + 6, w - 28, 24, text=title, color=tcol, size=18, align="left")

STATUS = [(None, GREY), (0, OKC), (1, WARN), (2, BAD)]          # pill background
G_OK, G_WARN, G_BAD, G_INFO = "#56c271", "#f2a33a", "#ef5350", "#8ab4ff"
ICONS = {"m365": "users-alt", "defender": "shield", "trend": "eye", "esg": "envelope", "dmarc": "envelope-check", "azure": "cloud", "aws": "cloud",
         "fortigate": "fire", "s2s": "exchange", "remote": "user", "fwlogin": "lock", "switches": "sitemap", "ad": "users-alt", "faz": "chart",
         "ems": "desktop", "nessus": "bug", "heimdal": "sync", "pdq": "box", "veeam": "database", "laptops": "desktop", "servers": "server",
         "socd": "shield", "noc": "monitor", "kev": "exclamation-triangle", "ce": "check-circle", "fresh": "comment-alt"}
def icon(name, path, x, y, s, fill="#c7cbd3"):
    elements.append({"type": "icon", "name": name, "config": {"path": {"mode": "fixed", "fixed": f"img/icons/unicons/{path}.svg"}, "fill": {"fixed": fill}},
                     "background": {"color": {"fixed": "transparent"}}, "border": {"color": {"fixed": "transparent"}, "width": 0},
                     "constraint": {"horizontal": "left", "vertical": "top"}, "placement": {"left": x, "top": y, "width": s, "height": s}})
def card_el(name, x, y, w, h, borderfield=None, border="#3a4252"):
    e = el(name, "rectangle", x, y, w, h, bg="#161a22", border=border, radius=10)
    e["border"] = {"color": {"fixed": border, **({"field": borderfield} if borderfield else {})}, "width": 2, "radius": 10}
    return e
BRIGHT = {OKC: G_OK, WARN: G_WARN, BAD: G_BAD}
CH = 104                                                     # card height
def tool(key, label, x, y, w, link, alerts=None, keym=None, feed=None):
    """A dark card: icon + name, a status pill (worst firing alert), one big key number and how old the data is.
    alerts: regex on alertname (None = no alert rules). keym: (label, expr, steps, unit). feed: (pushgateway job, amber s, red s)."""
    f = "st " + key
    if alerts:
        q(f'max(cabi:noc_alerts:severity{{alertname=~"{alerts}"}}) or vector(0)', f)
        style(f, STATUS, link=link, mappings=[{"type": "value", "options": {"0": {"text": "OK", "index": 0}, "1": {"text": "WARNING", "index": 1}, "2": {"text": "CRITICAL", "index": 2}}}])
        card_el("card " + key, x, y, w, CH, borderfield=f)
        icon("ico " + key, ICONS.get(key, "circle"), x + 12, y + 12, 22, fill="#c7cbd3")
        el(key, "text", x + 42, y + 8, w - 160, 30, text=label, color="#e6e9ef", size=15, align="left")
        el(f, "metric-value", x + w - 110, y + 11, 98, 24, field=f, bgfield=f, bg=GREY, size=12, radius=12)
    else:
        card_el("card " + key, x, y, w, CH, border="#3a4252")
        icon("ico " + key, ICONS.get(key, "circle"), x + 12, y + 12, 22, fill="#8e95a3")
        el(key, "text", x + 42, y + 8, w - 160, 30, text=label, color="#c7cbd3", size=15, align="left")
        el("pill " + key, "rectangle", x + w - 110, y + 11, 98, 24, text="no alerts" if keym else "not monitored", bg="#2a2f3a", color="#9aa0aa", size=12, radius=12)
    if keym:
        kl, expr, steps, unit = keym; kf = "key " + key
        q(expr, kf); style(kf, [(v, BRIGHT.get(c, c)) for v, c in steps], unit=unit, link=link)
        el(kf + " lbl", "text", x + 14, y + 44, w - 28, 16, text=kl, color="#8e95a3", size=12, align="left")
        el(kf, "metric-value", x + 14, y + 62, w - 160 if feed else w - 28, 36, field=kf, colorfield=kf, color="#e6e9ef", size=26, align="left")
    if feed:
        job, a, r = feed; af = "age " + key
        q(f'(time() - max(push_time_seconds{{job="{job}"}})) or vector(-1)', af)
        style(af, [(None, "#8e95a3"), (0, "#8e95a3"), (a, G_WARN), (r, G_BAD)], unit="s",
              mappings=[{"type": "value", "options": {"-1": {"text": "unknown", "color": "#6b7280", "index": 0}}}])
        el(af + " lbl", "text", x + w - 140, y + 64, 126, 14, text="updated", color="#6b7280", size=11, align="right")
        el(af, "metric-value", x + w - 140, y + 78, 126, 20, field=af, colorfield=af, color="#8e95a3", size=13, align="right")

N = lambda e: f"({e}) or vector(0)"
LOW = lambda a, b: [(None, OKC), (a, WARN), (b, BAD)]          # more is worse
INFO = [(None, "#8ab4ff")]
F15, F5, FH, F6H = (1800, 3600), (900, 1800), (7200, 21600), (28800, 57600)

# ---------------- layout: full-width lanes, up to 4 cards per row (design width 1580) ----------------
LW, GAP = 1560, 16
Y = 6
def section(key, title, edge, tcol, items, cols=4):
    """items: (key, label, alerts, keym, feed, link). Lays the cards out in rows of `cols` inside one lane."""
    global Y
    rows = (len(items) + cols - 1) // cols
    h = 36 + rows * (CH + 12) + 4
    lane(key, title, 10, Y, LW, h, None, edge, tcol)
    cw = (LW - 24 - (cols - 1) * GAP) // cols
    for i, (k, lbl, rx, km, fd, lk) in enumerate(items):
        r, c = divmod(i, cols)
        tool(k, lbl, 22 + c * (cw + GAP), Y + 36 + r * (CH + 12), cw, lk, rx, km, fd)
    Y += h + 12

N = lambda e: f"({e}) or vector(0)"
LOW = lambda a, b: [(None, OKC), (a, WARN), (b, BAD)]          # more is worse
INFO = [(None, "#8ab4ff")]
F15, F5, FH, F6H = (1800, 3600), (900, 1800), (7200, 21600), (28800, 57600)
FG = 'job="fortigate"'

section("cloud", "Cloud services", "#3d4a63", "#8ab4ff", [
 ("m365", "Microsoft 365 / Entra", "(?i).*(Entra|Login|Spray|Lockout|SignIn).*", ("Failed sign-ins 24h", N('sum(login_failures_24h{source="Entra ID",kind="failure"})'), LOW(200, 1000), None), ("logins",) + F15, ("Failed logins", "/d/cabi-failed-logins")),
 ("defender", "Defender & Intune", "(Ms|MS|Defender|SecureScore|Risky|Intune).*", ("High / critical incidents", N('sum(ms_incidents_open{severity=~"high|critical"})'), LOW(1, 3), None), ("mssecurity",) + F15, ("Microsoft Security", "/d/cabi-ms-security")),
 ("trend", "Trend Vision One", "(Tv1|TV1|Trend).*", ("Open alerts (high+)", N('sum(tv1_alerts_open{severity=~"high|critical"})'), LOW(1, 3), None), ("tv1",) + F15, ("Trend Vision One", "/d/cabi-tv1")),
 ("esg", "Libraesva email", "(?i)(Esg|Libraesva|Email).*", ("Threats blocked 24h", N('sum(esg_messages_24h{direction="incoming",category="Threat"})'), INFO, None), ("esg",) + F15, ("Email security", "/d/cabi-email-security")),
 ("azure", "Azure (prod AKS)", "(AKS|Aks).*", ("AKS alerts firing", N('count(cabi:noc_alerts{area="AKS"})'), LOW(1, 3), None), None, ("AKS Health", "/d/cabi-aks-health")),
 ("aws", "AWS & hosting", "(?i)aws.*", ("AWS alerts firing", N('count(cabi:noc_alerts{alertname=~"(?i)aws.*"})'), LOW(1, 3), None), ("aws",) + F15, ("NOC", "/d/cabi-noc")),
 ("dmarc", "PowerDMARC", None, None, None, None)])

section("edge", "Network edge - firewalls and VPNs", "#634a3d", "#ffb38a", [
 ("fortigate", "FortiGates (HQ + Silwood)", "(?i)fortigate.*", ("Firewalls in HA sync (worst site)", f'min(fortigate_ha_in_sync{{{FG}}})', [(None, BAD), (1, OKC)], None), ("fortigate",) + F5, ("Network", "/d/cabi-network-hq")),
 ("s2s", "Site-to-site VPNs", "(?i).*(Ipsec|Vpn|Tunnel).*", ("Tunnels down (Silwood, Azure, iOmart)", N(f'count(fortigate_ipsec_tunnel_up{{{FG}}} == 0)'), LOW(1, 2), None), None, ("Network", "/d/cabi-network-hq")),
 ("remote", "Remote-user VPN", "(?i).*(Ipsec|Vpn|Dialup).*", ("Connected now (FortiClient, NPS / RADIUS)", N(f'sum(fortigate_ipsec_dialup_connected{{{FG}}})'), INFO, None), None, ("Network", "/d/cabi-network-hq")),
 ("fwlogin", "Firewall admin logins", "(?i).*(AdminLogin|FirewallLogin).*", ("Failed admin logins 24h", N('sum(login_failures_24h{source="FortiGate",category="Firewall admin login"})'), LOW(1, 10), None), ("logins",) + F15, ("Failed logins", "/d/cabi-failed-logins"))])

section("hq", "HQ network and data centre (on-prem)", "#2f5e48", "#7fd3a6", [
 ("switches", "FortiSwitches (10)", "(?i)fortiswitch.*", ("Switches offline", N(f'count(fortigate_switch_up{{{FG}}} == 0)'), LOW(1, 2), None), ("fortigate",) + F5, ("Network", "/d/cabi-network-hq")),
 ("ad", "Active Directory + NPS", "(AD[A-Z]|DC[A-Z]|DomainController|Addc|ADDC).*", ("Lockouts 24h", N('sum(increase(addc_auth_failures_total{job="ad-dc",type="lockout"}[24h]))'), LOW(1, 20), None), None, ("Active Directory Map", "/d/cabi-ad-map")),
 ("faz", "FortiAnalyzer", "(Faz|FAZ).*", ("High / critical events 24h", N('sum(faz_alerts_24h{severity=~"high|critical"})'), LOW(1, 10), None), ("faz",) + F15, ("FortiAnalyzer", "/d/cabi-fortianalyzer")),
 ("ems", "FortiClient EMS", "(FortiClient|Ems|EMS).*", ("Endpoints with problems", N('max(ems_endpoints_with_problems)'), LOW(1, 25), None), ("ems",) + F15, ("FortiClient", "/d/cabi-forticlient")),
 ("nessus", "Nessus", "Nessus.*", ("EOL + exploited hosts", N('count(count by (host) (nessus_finding{kev="1"}) and on (host) count by (host) (nessus_finding{eol="1"}))'), LOW(1, 3), None), ("nessus",) + F6H, ("Nessus", "/d/cabi-nessus")),
 ("heimdal", "Heimdal patching", "(?i)heimdal.*", ("Servers missing updates > 14 days", N('sum(heimdal_endpoints_by_state{type="Server",state="Critical/Important missing > 14 days"})'), LOW(1, 5), None), ("heimdal",) + FH, ("Heimdal Patching", "/d/cabi-heimdal")),
 ("pdq", "PDQ Connect / Xensam", None, ("Laptops in use", 'sum(laptop_devices{class="laptop",status="Active"})', INFO, None), ("laptops",) + FH, ("Laptop Estate", "/d/cabi-laptops")),
 ("veeam", "Veeam B&R 13", "(?i).*veeam.*", ("Backup jobs failed", N('count(veeam_job_last_result == 2)'), LOW(1, 3), None), ("veeam",) + F15, ("Backups", "/d/cabi-backups"))])

section("ep", "Endpoints - required agents", "#4b3d63", "#c3a6ff", [
 ("laptops", "Laptops", "(?i).*laptop.*", ("With all agents: FortiClient, Trend, Defender / Intune, PDQ, Heimdal",
   '100 * max(laptop_required_all_ok) / scalar(sum(laptop_devices{class="laptop",status="Active"}))', [(None, BAD), (90, WARN), (98, OKC)], "percent"), ("laptops",) + FH, ("Laptop Estate", "/d/cabi-laptops")),
 ("servers", "Servers", "(?i).*(ServerEstate|ServerAgent|ServerNot|ServerMissing).*", ("Agents missing: Trend, Heimdal, monitoring",
   N('sum(server_required_agent{state="missing"})'), LOW(1, 5), None), ("servers",) + FH, ("Server Estate", "/d/cabi-servers111"))], cols=2)

section("soc", "Security operations - every tool above feeds Grafana through read-only collectors", "#5e5030", "#e0c27a", [
 ("socd", "SOC dashboard", ".*", ("Security alerts firing", N('count(cabi:noc_alerts{area="Security"})'), LOW(1, 3), None), None, ("SOC", "/d/cabi-soc")),
 ("noc", "NOC dashboard", ".*", ("All alerts firing (warning+)", N('count(cabi:noc_alerts{severity=~"warning|critical"})'), LOW(1, 10), None), None, ("NOC", "/d/cabi-noc")),
 ("kev", "CISA KEV", "(Kev|KEV).*", ("KEV alerts firing", N('count(cabi:noc_alerts{alertname=~"(Kev|KEV).*"})'), LOW(1, 3), None), None, ("CISA KEV", "/d/cabi-kev")),
 ("fresh", "Freshservice", "Freshservice.*", ("All collector feeds: stale over 1 h", N('count(time() - max by (job) (push_time_seconds{job!~"nessus|laptops|servers|heimdal|"}) > 3600)'), LOW(1, 2), None), ("freshservice",) + F5, ("Freshservice", "/d/cabi-freshservice")),
 ("ce", "Cyber Essentials Plus", None, None, None, ("Cyber Essentials", "/d/cabi-cyber-essentials"))])
# SOC box colour = worst Security-area alert, NOC = worst of all (override the generic regex)
for t in targets:
    if t["legendFormat"] == "st socd": t["expr"] = 'max(cabi:noc_alerts:severity{area="Security"}) or vector(0)'
    if t["legendFormat"] == "st noc": t["expr"] = 'max(cabi:noc_alerts:severity) or vector(0)'
# CE has no alerts of its own: make its box a link
for e in elements:
    if e["name"] == "pill ce": e["config"]["text"]["fixed"] = "open dashboard"
# Freshservice key tile shows collector health: rename its label
for e in elements:
    pass

el("note", "text", 22, Y + 4, 1540, 20, align="left", color="#8e95a3", size=12,
   text="Card border and pill = worst firing alert for that tool (green OK, orange warning, red critical, grey no alert rules). Big number = the one figure to watch; updated = time since its collector last sent data. Click a card for its dashboard.")

panel = {"id": 1, "type": "canvas", "title": "Security tools - live map", "datasource": DS,
    "description": "CABI security tools placed where they sit in the network, coloured by their alerts, with one key number and the age of each data feed.",
    "gridPos": {"x": 0, "y": 0, "w": 24, "h": 33}, "targets": targets,
    "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": OKC, "value": None}]},
                                 "decimals": 0, "noValue": "-"}, "overrides": overrides},
    "options": {"inlineEditing": False, "showAdvancedTypes": True, "panZoom": True, "infinitePan": False,
                "tooltip": {"mode": "element", "disableForOneClick": False},
                "root": {"type": "frame", "name": "root", "elements": elements, "background": {"color": {"fixed": "transparent"}},
                         "border": {"color": {"fixed": "transparent"}}, "constraint": {"horizontal": "left", "vertical": "top"}, "placement": {}}}}
dash = {"title": "Security Map", "uid": "cabi-security-map", "tags": ["security", "map", "cabi"],
    "description": "Live diagram of the CABI security tools portfolio by network zone.", "timezone": "browser",
    "editable": True, "graphTooltip": 0, "refresh": "5m", "time": {"from": "now-1h", "to": "now"}, "schemaVersion": 39, "version": 1,
    "links": [{"title": "SOC", "type": "link", "url": "/d/cabi-soc", "icon": "dashboard", "targetBlank": False, "tags": [], "asDropdown": False, "includeVars": False, "keepTime": False, "tooltip": ""},
              {"title": "Security dashboards", "type": "dashboards", "tags": ["security"], "asDropdown": True, "keepTime": True, "includeVars": False,
               "targetBlank": False, "icon": "external link", "tooltip": "", "url": ""}],
    "templating": {"list": [{"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus",
                             "current": {"text": "Prometheus", "value": "Prometheus"}, "hide": 2, "refresh": 1, "regex": "", "options": []}]},
    "annotations": {"list": []}, "panels": [panel]}
open(OUT, "w").write(json.dumps(dash, indent=2))
print("elements", len(elements), "queries", len(targets), "overrides", len(overrides), "->", OUT)

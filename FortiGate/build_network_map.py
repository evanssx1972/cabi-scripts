"""Network Map - Grafana Canvas: FortiGates, WAN, site VPNs, FortiLink switch fabric and FortiAPs (HQ + Silwood) with live status.
v4: one tile per FortiAP under the switch it is cabled to (green = connected, red = not), with its Wi-Fi client count,
    plus a Wi-Fi summary row (APs online, clients, unauthorised APs trying to join).
v5: the two HQ Virgin Media circuits (HSRP pair) as their own boxes between the Internet and the HQ WAN:
    link = FortiSwitch port the NTU/router is patched into (H-426E port16 = Oxford/BT, G-426E port16 = Winnersh/Vodafone),
    traffic = that port's counters, ping = blackbox ICMP probe of the HSRP gateway VIP (job="circuit-ping", circuit-ping-probe.yaml).
    AP list comes from fortigate_ap_up (collector reads monitor/wifi/managed_ap + LLDP). Add new APs to AP_GROUPS and re-run."""
import json, os
DS = {"type": "prometheus", "uid": "${datasource}"}
J = 'job="fortigate"'
GREEN, ORANGE, RED, BLUE, GREY = "green", "orange", "red", "blue", "#5a5f6a"
NET = "/d/cabi-network-hq"
OUT = os.environ.get("OUT", "network-map-dashboard.json")
# links discovered from fortigate_switch_port_up{role!="access"} (switch -> peers); expected = number of links of that role
HQ_ACCESS = ["A-448D", "B-448D", "C-448D", "D-448D", "E-426E", "F-426E", "G-426E", "H-426E"]
# FortiAPs per switch, in switch-port order (from fortigate_ap_up switch/port labels, Dec 2026)
AP_GROUPS = {
    "E-426E": ["AP-11", "AP-6", "AP-1", "AP-4", "AP-9", "AP-2"],
    "F-426E": ["AP-10", "AP-8", "AP-3", "AP-7", "AP-12", "AP-5"],
    "G-426E": ["AP-14", "AP-18", "AP-16", "AP-15"],
    "H-426E": ["AP-22", "AP-17", "AP-21", "AP-20", "AP-19", "AP-13"],
    "HAMILTON SW": ["AP-018", "AP-019", "AP-017", "AP-016", "AP-015", "AP-014"],   # FortiSwitch S426EFTF23005241
    "GH_SW": ["AP-GH02", "AP-GH01"],
    "LEEs_CORE1_SW": ["AP-003", "AP-001", "AP-002", "AP-004", "AP-005", "AP-010", "AP-006", "AP-007"],
    "LEEs_CORE2_SW": ["AP-008", "AP-009", "AP-012", "AP-011", "AP-013"],
}
# HQ internet circuits (HSRP_HQ_Internet_Circuit.docx): key, label, circuit no., switch, port, HSRP VIP
CIRCUITS = [("HQ BT", "Oxford · BT", "CAL343151", "H-426E", "port16", "86.12.136.193"),
            ("HQ VF", "Winnersh · Vodafone", "CAL343156", "G-426E", "port16", "86.12.136.225")]
targets, overrides, elements = [], [], []
ref = iter([chr(65 + i) for i in range(26)] + [a + b for a in "ABCD" for b in "ABCDEFGHIJKLMNOPQRSTUVWXYZ"])

def q(expr, legend):
    targets.append({"datasource": DS, "expr": expr, "legendFormat": legend, "refId": next(ref), "instant": True, "range": False})
def style(field, steps=None, mappings=None, unit=None, decimals=0, links=None):
    props = [{"id": "color", "value": {"mode": "thresholds"}}]
    if steps: props.append({"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": c, "value": v} for v, c in steps]}})
    if mappings: props.append({"id": "mappings", "value": mappings})
    if unit: props.append({"id": "unit", "value": unit})
    if decimals is not None: props.append({"id": "decimals", "value": decimals})
    if links: props.append({"id": "links", "value": [{"title": t, "url": u, "targetBlank": False} for t, u in links]})
    overrides.append({"matcher": {"id": "byName", "options": field}, "properties": props})
def style_re(regex, steps=None, mappings=None, unit=None, decimals=0, links=None):
    style("x", steps, mappings, unit, decimals, links)
    overrides[-1]["matcher"] = {"id": "byRegexp", "options": regex}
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
def link_steps(expected): return [(None, RED), (1, ORANGE if expected > 1 else GREEN), (expected, GREEN)] if expected > 1 else [(None, RED), (1, GREEN)]
UPMAP = [{"type": "value", "options": {"1": {"text": "Up", "index": 0}, "0": {"text": "DOWN", "index": 1}}}]

# ---------------- per-switch data (all switches in one query each) ----------------
q('(max by (switch) (fortigate_switch_up{%s}) * (2 - min by (switch) (fortigate_switch_health_ok{%s}))) or max by (switch) (fortigate_switch_up{%s})' % (J, J, J), "{{switch}} state")
q('max by (switch) (fortigate_switch_cpu_percent{%s})' % J, "{{switch}} cpu")
q('count by (switch) (fortigate_switch_port_up{%s} == 1)' % J, "{{switch}} ports")
q('sum by (switch, role) (fortigate_switch_port_up{%s,role!="access"})' % J, "{{switch}} {{role}}")
def switch(name, x, y, w=140):
    style(name + " state", steps=[(None, RED), (1, GREEN), (2, ORANGE)],
          mappings=[{"type": "value", "options": {"0": {"text": "OFFLINE", "index": 0}}}], links=[("Network dashboard", NET)])
    style(name + " cpu", steps=[(None, "#2f6b3a"), (70, "#8a6d1a"), (90, "#8e2b2b")], unit="percent")
    style(name + " ports", steps=[(None, "#3a4252")])
    el(name, "rectangle", x, y, w, 32, text=name, bgfield=name + " state", size=14)
    half = w // 2
    el(name + " cpu", "metric-value", x, y + 34, half - 2, 20, field=name + " cpu", bgfield=name + " cpu", size=11, radius=4)
    el(name + " ports", "metric-value", x + half + 2, y + 34, half - 2, 20, field=name + " ports", bgfield=name + " ports", size=11, radius=4)
    return name
def link_field(sw, role, expected):
    f = "%s %s" % (sw, role); style(f, steps=link_steps(expected)); return f

# ---------------- top: internet + external VPN peers ----------------
el("Internet", "ellipse", 700, 6, 300, 52, text="Internet", bg="#2b3040", border="#8e95a3", size=15,
   conns=[line("HQ BT", -0.9, -0.3, 0, 1), line("HQ VF", -0.4, -0.9, 0, 1), line("SIL WAN", 0.7, -0.6, 0, 1)])
el("Azure", "rectangle", 40, 150, 190, 44, text="Azure (WIRE)", bg="#24406b", border="#5b8ad6", size=14)
el("iOmart", "rectangle", 1060, 6, 190, 44, text="iOmart NSX", bg="#3b3550", border="#9a86d6", size=14)

# ---------------- lanes ----------------
LANE_H = 850   # v4: was 690, taller for the AP rows
el("lane HQ", "rectangle", 10, 70, 1240, LANE_H, bg="rgba(80,120,200,0.06)", border="#3d4a63", radius=10)
el("title HQ", "text", 22, 76, 400, 24, text="HQ  (Wallingford)", color="#8ab4ff", size=16, align="left")
el("lane SIL", "rectangle", 1270, 70, 520, LANE_H, bg="rgba(60,160,110,0.06)", border="#2f5e48", radius=10)
el("title SIL", "text", 1282, 76, 400, 24, text="SILWOOD", color="#7fd3a6", size=16, align="left")

# ---------------- WAN links ----------------
def wan(key, site, iface, x, y):
    f = key + " wan"
    q('min(fortigate_interface_up{%s,site="%s",interface="%s"})' % (J, site, iface), f); style(f, steps=[(None, RED), (1, GREEN)], mappings=UPMAP, links=[("Network dashboard", NET)])
    q('sum(rate(fortigate_interface_rx_bytes_total{%s,site="%s",interface="%s"}[10m])) * 8' % (J, site, iface), key + " in")
    q('sum(rate(fortigate_interface_tx_bytes_total{%s,site="%s",interface="%s"}[10m])) * 8' % (J, site, iface), key + " out")
    style(key + " in", steps=[(None, "#3a4252")], unit="bps", decimals=1); style(key + " out", steps=[(None, "#3a4252")], unit="bps", decimals=1)
    el(key + " WAN lbl", "text", x, y - 20, 220, 18, text="Internet link  %s" % iface, color="#c7cbd3", size=12)
    el(key + " WAN", "rectangle", x, y, 220, 34, field=f, bgfield=f, size=14, conns=[line(key + " FG", 0, -1, 0, 1, field=f)])
    el(key + " in lbl", "text", x, y + 36, 24, 20, text="in", color="#c7cbd3", size=11)
    el(key + " in", "metric-value", x + 24, y + 36, 84, 20, field=key + " in", bgfield=key + " in", size=11, radius=4)
    el(key + " out lbl", "text", x + 110, y + 36, 28, 20, text="out", color="#c7cbd3", size=11)
    el(key + " out", "metric-value", x + 138, y + 36, 82, 20, field=key + " out", bgfield=key + " out", size=11, radius=4)
wan("HQ", "HQ", "VIRGIN-WAN", 460, 130)

# ---------------- HQ internet circuits (v5) ----------------
def circuit(key, label, cal, sw, port, vip, x, y, w, side):
    f = key + " state"
    P = '{%s,switch="%s",port="%s"}' % (J, sw, port)
    # 3 = link up + gateway answers ping, 1 = link up but no ping reply, 0 = link down (no ping probe yet -> treated as answering)
    q('max(fortigate_switch_port_up%s) * (1 + 2 * (max(probe_success{job="circuit-ping",instance="%s"}) or vector(1)))' % (P, vip), f)
    style(f, steps=[(None, RED), (1, ORANGE), (3, GREEN)],
          mappings=[{"type": "value", "options": {"3": {"text": label, "index": 0}, "1": {"text": label + " - NO PING", "index": 1},
                                                 "0": {"text": label + " - LINK DOWN", "index": 2}}}], links=[("Network dashboard", NET)])
    q('sum(rate(fortigate_switch_port_rx_bytes_total%s[10m])) * 8' % P, key + " in")
    q('sum(rate(fortigate_switch_port_tx_bytes_total%s[10m])) * 8' % P, key + " out")
    q('(max(probe_duration_seconds{job="circuit-ping",instance="%s"}) * 1000) or vector(-1)' % vip, key + " ping")
    style(key + " in", steps=[(None, "#3a4252")], unit="bps", decimals=1); style(key + " out", steps=[(None, "#3a4252")], unit="bps", decimals=1)
    style(key + " ping", steps=[(None, "#3a4252"), (0, "#2f6b3a"), (30, "#8a6d1a"), (100, "#8e2b2b")], unit="ms", decimals=1,
          mappings=[{"type": "value", "options": {"-1": {"text": "no ping data", "index": 0}}}])
    el(key, "rectangle", x, y, w, 26, field=f, bg=GREY, bgfield=f, size=11, radius=4,
       conns=[line("HQ WAN", side, 0, -side, 0.4, field=f, width=3)])
    third = (w - 4) // 3
    for i, (m, lbl) in enumerate([("in", "in"), ("out", "out"), ("ping", "ping")]):
        el("%s %s" % (key, m), "metric-value", x + i * (third + 2), y + 28, third, 18, field="%s %s" % (key, m), bgfield="%s %s" % (key, m), size=10, radius=3)
    el(key + " sub", "text", x, y + 47, w, 14, text="%s · %s %s · gw .%s" % (cal, sw, port.replace("port", "p"), vip.split(".")[-1]), color="#8e95a3", size=9)
for (key, label, cal, sw, port, vip), (x, w, side) in zip(CIRCUITS, [(232, 210, 1), (708, 182, -1)]):
    circuit(key, label, cal, sw, port, vip, x, 82, w, side)
wan("SIL", "Silwood", "port13", 1420, 130)

# ---------------- FortiGates ----------------
HA = ('min((((fortigate_ha_members{%s,site="HQ"} >= bool 2) * 2 + fortigate_ha_in_sync{%s,site="HQ"})))' % (J, J))
q(HA, "HQ ha"); style("HQ ha", steps=[(None, RED), (2, ORANGE), (3, GREEN)],
                      mappings=[{"type": "value", "options": {"3": {"text": "FortiGate 400F HA - in sync", "index": 0}, "2": {"text": "HA OUT OF SYNC", "index": 1},
                                                             "1": {"text": "HA - ONE UNIT ONLY", "index": 2}, "0": {"text": "HA - ONE UNIT ONLY", "index": 3}}}],
                      links=[("Network dashboard", NET)])
q('max(fortigate_up{%s,site="Silwood"})' % J, "SIL ha"); style("SIL ha", steps=[(None, RED), (1, GREEN)],
      mappings=[{"type": "value", "options": {"1": {"text": "FortiGate 100F", "index": 0}, "0": {"text": "FortiGate - NO DATA", "index": 1}}}], links=[("Network dashboard", NET)])
def fg(key, site, x, y, w):
    for m, expr, unit, steps in [("cpu", 'max(fortigate_cpu_percent{%s,site="%s"})', "percent", [(None, "#2f6b3a"), (70, "#8a6d1a"), (85, "#8e2b2b")]),
                                 ("mem", 'max(fortigate_memory_percent{%s,site="%s"})', "percent", [(None, "#2f6b3a"), (75, "#8a6d1a"), (85, "#8e2b2b")]),
                                 ("sess", 'max(fortigate_sessions{%s,site="%s"})', "short", [(None, "#3a4252")]),
                                 ("users", 'sum(fortigate_ipsec_dialup_connected{%s,site="%s"}) or vector(0)', "short", [(None, "#3a4252")])]:
        q(expr % (J, site), "%s %s" % (key, m)); style("%s %s" % (key, m), steps=steps, unit=unit)
    return el(key + " FG", "rectangle", x, y, w, 40, field=key + " ha", bgfield=key + " ha", size=14)
def fg_stats(key, x, y):
    for i, (m, label) in enumerate([("cpu", "CPU"), ("mem", "Memory"), ("sess", "Sessions"), ("users", "VPN users")]):
        cx = x + i * 78
        el("%s %s lbl" % (key, m), "text", cx, y, 74, 16, text=label, color="#c7cbd3", size=10)
        el("%s %s" % (key, m), "metric-value", cx, y + 16, 74, 20, field="%s %s" % (key, m), bgfield="%s %s" % (key, m), size=11, radius=4)
hqfg = fg("HQ", "HQ", 415, 245, 310); fg_stats("HQ", 415, 289)
silfg = fg("SIL", "Silwood", 1405, 245, 250); fg_stats("SIL", 1375, 289)

# ---------------- site VPNs ----------------
def vpn(key, site, tunnel):
    f = "vpn " + key
    q('max(fortigate_ipsec_tunnel_up{%s,site="%s",tunnel="%s"})' % (J, site, tunnel), f)
    style(f, steps=[(None, RED), (1, GREEN)], mappings=[{"type": "value", "options": {"1": {"text": "VPN up", "index": 0}, "0": {"text": "VPN DOWN", "index": 1}}}],
          links=[("Network dashboard", NET)])
    return f
f_hs = vpn("hq-silwood", "HQ", "SILWOOD"); f_az = vpn("hq-azure", "HQ", "WIRE-S2S-Azure")
f_hi = vpn("hq-iomart", "HQ", "VPN iOmart NSX"); f_si = vpn("sil-iomart", "Silwood", "VPN iOmart NSX")
hqfg["connections"] = [line("SIL FG", 1, 0, -1, 0, field=f_hs, width=3), line("Azure", -1, 0, 1, 0, field=f_az, width=3),
                       line("iOmart", 0.8, 1, -1, 0, field=f_hi, width=3),
                       line("CORE-1", -0.5, -1, 0, 1, field=link_field("CORE-1", "fortilink", 2)),
                       line("CORE-2", 0.5, -1, 0, 1, field=link_field("CORE-2", "fortilink", 2))]
silfg["connections"] = [line("iOmart", -0.8, 1, 1, 0, field=f_si, width=3),
                        line("LEEs_CORE2_SW", 0.3, -1, 0, 1, field=link_field("LEEs_CORE2_SW", "fortilink", 1))]
el("vpn hs tile", "rectangle", 905, 250, 130, 26, field=f_hs, bgfield=f_hs, size=12, radius=4)
el("vpn hs lbl", "text", 880, 230, 180, 18, text="VPN HQ <-> Silwood", color="#c7cbd3", size=11)
el("vpn az tile", "rectangle", 40, 200, 190, 24, field=f_az, bgfield=f_az, size=12, radius=4)
el("vpn hi lbl", "text", 1010, 56, 190, 16, text="HQ -> iOmart", color="#c7cbd3", size=11)
el("vpn hi tile", "rectangle", 1030, 72, 150, 22, field=f_hi, bgfield=f_hi, size=11, radius=4)
el("vpn si lbl", "text", 1270, 56, 190, 16, text="Silwood -> iOmart", color="#c7cbd3", size=11)
el("vpn si tile", "rectangle", 1290, 72, 150, 22, field=f_si, bgfield=f_si, size=11, radius=4)

# ---------------- HQ switch fabric ----------------
el("fabric HQ", "text", 22, 370, 700, 20, text="FortiLink switch fabric  (box colour = online / health; CPU · ports up; line colour = link status)",
   color="#c7cbd3", size=12, align="left")
switch("CORE-1", 255, 410, 200); switch("CORE-2", 685, 410, 200)
core1 = next(e for e in elements if e["name"] == "CORE-1")
core1["connections"] = [line("CORE-2", 1, 0, -1, 0, field=link_field("CORE-1", "mclag-icl", 2), width=4)]
el("mclag lbl", "text", 495, 404, 150, 18, text="MCLAG", color="#c7cbd3", size=11)
for i, sw in enumerate(HQ_ACCESS):
    x = 25 + i * 152
    switch(sw, x, 620, 140)
    e = next(el_ for el_ in elements if el_["name"] == sw)
    f = link_field(sw, "uplink", 2)
    e["connections"] = [line("CORE-1", -0.3, 1, 0, -1, field=f), line("CORE-2", 0.3, 1, 0, -1, field=f)]
el("access lbl", "text", 22, 596, 600, 18, text="Access switches (each dual-homed to CORE-1 and CORE-2)", color="#c7cbd3", size=11, align="left")

# ---------------- Silwood switch fabric ----------------
switch("LEEs_CORE1_SW", 1290, 410, 220); switch("LEEs_CORE2_SW", 1555, 410, 220)
lc1 = next(e for e in elements if e["name"] == "LEEs_CORE1_SW")
lc1["connections"] = [line("LEEs_CORE2_SW", 1, 0, -1, 0, field=link_field("LEEs_CORE1_SW", "mclag-icl", 1), width=4)]
switch("HAMILTON SW", 1300, 620, 200); switch("GH_SW", 1565, 620, 200)
ham = next(e for e in elements if e["name"] == "HAMILTON SW"); fh = link_field("HAMILTON SW", "uplink", 2)
ham["connections"] = [line("LEEs_CORE1_SW", -0.2, 1, 0, -1, field=fh), line("LEEs_CORE2_SW", 0.4, 1, -0.4, -1, field=fh)]
gh = next(e for e in elements if e["name"] == "GH_SW")
gh["connections"] = [line("LEEs_CORE2_SW", 0, 1, 0.2, -1, field=link_field("GH_SW", "uplink", 1))]

# ---------------- FortiAPs (v4) ----------------
# one query each for all APs; field names "<ap> ap" (1 connected / 0 not) and "<ap> wifi" (clients)
q('max by (ap) (fortigate_ap_up{%s})' % J, "{{ap}} ap")
q('sum by (ap) (fortigate_ap_clients{%s})' % J, "{{ap}} wifi")
style_re(r".* ap$", steps=[(None, RED), (1, "#2e7d4f")])
style_re(r".* wifi$", steps=[(None, "#2b303b")], unit="suffix: clients")
APW, APGAP, PITCH = None, 4, 38
def ap_grid(sw, x, y, w, cols, caption=None):
    """Tiles for the APs on switch `sw`: name box coloured by status, client count underneath. Returns bottom y."""
    aps = AP_GROUPS[sw]
    if caption:
        el("cap " + sw, "text", x, y, w, 14, text=caption, color="#8e95a3", size=10, align="left"); y += 16
    tw = (w - APGAP * (cols - 1)) // cols
    for i, ap in enumerate(aps):
        cx, cy = x + (i % cols) * (tw + APGAP), y + (i // cols) * PITCH
        el(ap, "rectangle", cx, cy, tw, 18, text=ap, bg=GREY, bgfield=ap + " ap", size=10, radius=3)
        el(ap + " clients", "metric-value", cx, cy + 18, tw, 15, field=ap + " wifi", bgfield=ap + " wifi", color="#c7cbd3", size=9, radius=3)
    return y + ((len(aps) + cols - 1) // cols) * PITCH
el("ap lbl HQ", "text", 22, 680, 700, 16, text="FortiAPs on each switch (green = connected, red = not; Wi-Fi clients underneath)",
   color="#c7cbd3", size=11, align="left")
for i, sw in enumerate(HQ_ACCESS):
    if sw in AP_GROUPS: ap_grid(sw, 25 + i * 152, 700, 140, 2)
el("ap lbl SIL", "text", 1282, 680, 500, 16, text="FortiAPs (green = connected, red = not)", color="#c7cbd3", size=11, align="left")
yl = ap_grid("HAMILTON SW", 1290, 700, 230, 3, "on HAMILTON SW")
ap_grid("LEEs_CORE1_SW", 1290, yl + 6, 230, 4, "on LEEs_CORE1_SW")
yr = ap_grid("GH_SW", 1555, 700, 220, 3, "on GH_SW")
ap_grid("LEEs_CORE2_SW", 1555, yr + 6, 220, 3, "on LEEs_CORE2_SW")

# Wi-Fi summary row (HQ lane, under the AP grids)
known = 'ap=~"AP-.*"'
for key, expr, steps, unit in [
        ("wifi hq on", 'count(fortigate_ap_up{%s,site="HQ",%s} == 1) or vector(0)' % (J, known), [(None, "#3a4252")], None),
        ("wifi hq all", 'count(fortigate_ap_up{%s,site="HQ",%s}) or vector(0)' % (J, known), [(None, "#3a4252")], None),
        ("wifi sil on", 'count(fortigate_ap_up{%s,site="Silwood",%s} == 1) or vector(0)' % (J, known), [(None, "#3a4252")], None),
        ("wifi sil all", 'count(fortigate_ap_up{%s,site="Silwood",%s}) or vector(0)' % (J, known), [(None, "#3a4252")], None),
        ("wifi down", 'count(fortigate_ap_up{%s,%s} == 0) or vector(0)' % (J, known), [(None, "#2e7d4f"), (1, RED)], None),
        ("wifi clients", 'sum(fortigate_ap_clients{%s}) or vector(0)' % J, [(None, "#3a4252")], None),
        ("wifi rogue", 'count(fortigate_ap_up{%s,ap!~"AP-.*"} == 0) or vector(0)' % J, [(None, "#2e7d4f"), (1, ORANGE)], None)]:
    q(expr, key); style(key, steps=steps, unit=unit)
SY = 860
el("wifi title", "text", 22, SY, 60, 22, text="Wi-Fi", color="#8ab4ff", size=13, align="left")
x = 80
for label, field, w in [("HQ APs up", "wifi hq on", 40), ("of", "wifi hq all", 40), ("Silwood APs up", "wifi sil on", 40),
                        ("of", "wifi sil all", 40), ("APs not connected", "wifi down", 40), ("Wi-Fi clients", "wifi clients", 60),
                        ("Unknown APs trying to join", "wifi rogue", 40)]:
    lw = 7 * len(label) + 8
    el("lbl " + field, "text", x, SY, lw, 22, text=label, color="#c7cbd3", size=11, align="left")
    el(field, "metric-value", x + lw, SY, w, 22, field=field, bgfield=field, size=12, radius=4)
    x += lw + w + (8 if label == "HQ APs up" or label == "Silwood APs up" else 28)

# ---------------- footer ----------------
FY = 70 + LANE_H + 10
q('time() - max(fortigate_collector_last_run_timestamp{%s})' % J, "age"); style("age", steps=[(None, GREEN), (900, ORANGE), (1800, RED)], unit="s")
el("age lbl", "text", 22, FY, 155, 20, text="FortiGate data last read", color="#8e95a3", size=11, align="left")
el("age", "metric-value", 180, FY, 100, 20, field="age", bgfield="age", size=11, radius=4)
el("note", "text", 300, FY, 1480, 20, text="Read every 5 minutes from the FortiGate REST API (read-only). Hover over a box for the full Network dashboard.",
   color="#8e95a3", size=11, align="left")

panel = {"id": 1, "type": "canvas", "title": "Network - live map (FortiGates, VPNs, FortiSwitches, FortiAPs)", "datasource": DS,
    "description": "HQ and Silwood FortiGates, internet links, site-to-site VPNs, the FortiLink switch fabric and FortiAPs with live status. Line colour = link status.",
    "gridPos": {"x": 0, "y": 0, "w": 24, "h": 33}, "targets": targets,
    "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": [{"color": GREEN, "value": None}]},
                                 "mappings": [], "decimals": 0}, "overrides": overrides},
    "options": {"inlineEditing": False, "showAdvancedTypes": True, "panZoom": True, "infinitePan": False,
                "tooltip": {"mode": "element", "disableForOneClick": False},
                "root": {"type": "frame", "name": "root", "elements": elements, "background": {"color": {"fixed": "transparent"}},
                         "border": {"color": {"fixed": "transparent"}}, "constraint": {"horizontal": "left", "vertical": "top"}, "placement": {}}}}
dash = {"title": "Network Map", "uid": "cabi-network-map", "tags": ["network", "fortigate", "map", "cabi"],
    "description": "Live diagram of FortiGates, internet links, VPNs, FortiSwitches and FortiAPs at HQ and Silwood.", "timezone": "browser", "editable": True,
    "graphTooltip": 0, "refresh": "1m", "time": {"from": "now-1h", "to": "now"}, "schemaVersion": 39, "version": 1,
    "links": [{"title": "CABI dashboards", "type": "dashboards", "tags": ["cabi"], "asDropdown": True, "keepTime": True, "includeVars": False,
               "targetBlank": False, "icon": "external link", "tooltip": "", "url": ""}],
    "templating": {"list": [{"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus",
                             "current": {"text": "Prometheus", "value": "Prometheus"}, "hide": 2, "refresh": 1, "regex": "", "options": []}]},
    "annotations": {"list": []}, "panels": [panel]}
names = [e["name"] for e in elements]
assert len(names) == len(set(names)), "duplicate element names: %s" % sorted({n for n in names if names.count(n) > 1})
open(OUT, "w").write(json.dumps(dash, indent=2))
print("wrote", OUT, "elements", len(elements), "queries", len(targets), "overrides", len(overrides))

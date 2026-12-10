#!/usr/bin/env python3
"""Builds the Infrastructure source dashboard (uid cabi-infra), shown as the "Infrastructure" tab of the NOC hub. Replaces WhatsUp Gold.
   python3 build_infra_dashboard.py      -> infra-dashboard.json (import to Archive, then republish the NOC hub)
Data: infra:* recording rules (infra-rules.yaml, generated from infra-devices.csv by build_infra_targets.py) over the
infra-blackbox probes (ping, HTTP/HTTPS, DNS, TCP) and the Meraki collector."""
import json

PROM = {"type": "prometheus", "uid": "PBFA97CFB590B2093"}
S = 'site=~"$infra_site", type=~"$infra_type", criticality=~"$infra_crit"'
DEVL = "device, site, type, criticality, gateway, parent, alerts"
P, NID, Yp = [], [0], [0]


def nid():
    NID[0] += 1
    return NID[0]


def place(w, h):
    x, y, rowh = place.x, Yp[0], place.rowh
    if x + w > 24: x, y, rowh = 0, y + rowh, 0
    place.x, place.rowh, Yp[0] = x + w, max(rowh, h), y
    return {"x": x, "y": y, "w": w, "h": h}


place.x, place.rowh = 0, 0


def newline():
    Yp[0] += place.rowh; place.x, place.rowh = 0, 0


def row(title, collapsed=False, panels=None):
    newline()
    P.append({"id": nid(), "type": "row", "title": title, "collapsed": collapsed, "gridPos": {"x": 0, "y": Yp[0], "w": 24, "h": 1}, "panels": panels or []})
    Yp[0] += 1


def steps(*pairs): return [{"color": c, "value": v} for v, c in zip(pairs[0::2], pairs[1::2])]
def z(e): return f'(({e}) or vector(0))'
def q(ref, expr, fmt="table"): return {"refId": ref, "datasource": PROM, "expr": expr, "instant": True, "range": False, "format": fmt}
def ov(name, props): return {"matcher": {"id": "byName", "options": name}, "properties": props}
def width(w): return {"id": "custom.width", "value": w}
def colour(): return {"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}}
def vmap(d): return {"id": "mappings", "value": [{"type": "value", "options": {k: {"text": t, "color": c, "index": i} for i, (k, (t, c)) in enumerate(d.items())}}]}


BAD = steps(None, "green", 1, "red")
WARN = steps(None, "green", 1, "orange")
BLUE = steps(None, "blue")
STATE = {"0": ("OK", "green"), "1": ("Up, monitor down", "orange"), "2": ("DOWN", "red")}
UPDOWN = {"1": ("UP", "green"), "0": ("DOWN", "red")}


def tile(name, expr, st, desc, unit="short", novalue="0", w=3, link=None):
    P.append({"id": nid(), "type": "stat", "title": "", "description": desc, "datasource": PROM, "gridPos": place(w, 4),
              "targets": [{"refId": "A", "datasource": PROM, "expr": expr, "instant": True, "legendFormat": name}],
              "fieldConfig": {"defaults": {"unit": unit, "decimals": 0, "noValue": novalue, "color": {"mode": "thresholds"},
                                           "thresholds": {"mode": "absolute", "steps": st},
                                           **({"links": [{"title": "Show the list", "url": link}]} if link else {})}, "overrides": []},
              "options": {"colorMode": "background", "graphMode": "none", "textMode": "value_and_name", "justifyMode": "center",
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})


def multistat(title, desc, expr, legend, st, mappings=None, unit="short", h=5, novalue="No data"):
    P.append({"id": nid(), "type": "stat", "title": title, "description": desc, "datasource": PROM, "gridPos": place(24, h),
              "targets": [{"refId": "A", "datasource": PROM, "expr": expr, "instant": True, "legendFormat": legend}],
              "fieldConfig": {"defaults": {"unit": unit, "decimals": 0, "noValue": novalue, "color": {"mode": "thresholds"},
                                           "thresholds": {"mode": "absolute", "steps": st},
                                           "links": [{"title": "Only ${__field.labels.site}", "url": "/d/cabi-infra?var-infra_site=${__field.labels.site}&${__url_time_range}"}],
                                           **({"mappings": mappings} if mappings else {})}, "overrides": []},
              "options": {"colorMode": "background", "graphMode": "none", "textMode": "value_and_name", "justifyMode": "center",
                          "orientation": "vertical", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})


def text(md, h=3):
    P.append({"id": nid(), "type": "text", "title": "", "gridPos": place(24, h), "options": {"mode": "markdown", "content": md}})


def table(title, desc, targets, rename, order, overrides, novalue, sort=None, desc_sort=False, h=12, panel_list=None, w=24):
    excl = {"Time": True, **{f"Time {i}": True for i in range(1, 9)}}
    p = {"id": nid(), "type": "table", "title": title, "description": desc, "datasource": PROM,
         "gridPos": place(w, h) if panel_list is None else {"x": 0, "y": Yp[0] + 1, "w": 24, "h": h},
         "targets": targets,
         "transformations": [{"id": "merge", "options": {}},
                             {"id": "organize", "options": {"excludeByName": excl, "renameByName": rename,
                                                            "indexByName": {k: i for i, k in enumerate(order)}}},
                             {"id": "filterFieldsByName", "options": {"include": {"names": [rename.get(k, k) for k in order]}}}],
         "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": False},
                     "sortBy": [{"displayName": sort, "desc": desc_sort}] if sort else []},
         "fieldConfig": {"defaults": {"custom": {"align": "left", "filterable": True, "cellOptions": {"type": "auto"}}, "noValue": novalue},
                         "overrides": overrides}}
    (P if panel_list is None else panel_list).append(p)
    return p


def chart(title, desc, expr, legend, unit, w=24, h=8, st=None):
    P.append({"id": nid(), "type": "timeseries", "title": title, "description": desc, "datasource": PROM, "gridPos": place(w, h),
              "targets": [{"refId": "A", "datasource": PROM, "expr": expr, "legendFormat": legend, "range": True, "instant": False}],
              "fieldConfig": {"defaults": {"unit": unit, "min": 0, "custom": {"lineWidth": 2, "fillOpacity": 0, "showPoints": "never", "spanNulls": False},
                                           **({"thresholds": {"mode": "absolute", "steps": st}} if st else {})}, "overrides": []},
              "options": {"legend": {"displayMode": "table", "placement": "right", "calcs": ["lastNotNull", "max"]}, "tooltip": {"mode": "multi", "sort": "desc"}}})


REN = {"device": "Device", "site": "Site", "type": "Type", "criticality": "Criticality", "alerts": "Alerts", "parent": "Behind",
       "check": "Check", "instance": "Target", "address": "Address", "checks": "Checks", "notes": "Notes", "gateway": "Gateway",
       "Value #A": "State", "Value #B": "Ping", "Value #C": "Up (7 days)", "Value": "State"}
COMMON = [ov("Device", [width(240)]), ov("Site", [width(105)]), ov("Type", [width(140)]), ov("Criticality", [width(95)]),
          ov("Alerts", [width(70), vmap({"no": ("off", "#8e8e8e"), "yes": ("on", "transparent")})]),
          ov("State", [colour(), vmap(STATE), width(120)]),
          ov("Ping", [{"id": "unit", "value": "ms"}, {"id": "decimals", "value": 1}, width(80), {"id": "noValue", "value": "-"}]),
          ov("Up (7 days)", [{"id": "unit", "value": "percent"}, {"id": "decimals", "value": 2}, colour(),
                             {"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, "red", 99, "orange", 99.9, "green")}}, width(105)]),
          ov("Behind", [width(170)])]

# reboots / updates (whole estate - these are per server, not per device in the list, so the Site/Type filters don't apply)
REBOOT = ('(max by (instance) (cabi_reboot_pending_any{job="windows"}) == 1)'
          ' or (max by (instance) (cabi_linux_reboot_required) == 1)')
UPDATES = ('count by (instance) (windows_update_pending_info{job="windows"})'
           ' or (max by (instance) (cabi_linux_updates_pending_packages) > 0)')

# ================================================================ Overview
row("Overview - every server, switch, firewall and access point")

newline()
tile("Devices", z(f"count(infra:device_info{{{S}}})"), BLUE, "Devices in the list (infra-devices.csv) for the sites and types picked at the top.")
tile("Up", z(f"count(infra:device_state{{{S}}} == 0)"), steps(None, "green"), "Devices that answer ping (or are online in Meraki) and pass all their other checks.")
tile("Down", z(f'count(infra:device_state{{{S}}} == 2)'), BAD, "Devices not answering ping (or offline in Meraki). Click for the list.",
     link="/d/cabi-infra?viewPanel=panel-DOWN&${__url_time_range}")
tile("Up, monitor down", z(f'count(infra:device_state{{{S}}} == 1)'), WARN,
     "Devices that answer ping but a web, DNS or port check fails: the box is up, the service on it isn't. Click for the list.",
     link="/d/cabi-infra?viewPanel=panel-MONITORS&${__url_time_range}")
tile("No agent", z(f"count(infra:agent_missing{{{S}}})"), WARN,
     "Servers that should run the monitoring agent (windows_exporter / node_exporter: disks, CPU, memory, services) but are not reporting. Click for the list.",
     link="/d/cabi-infra?viewPanel=panel-AGENTS&${__url_time_range}")
tile("Reboot needed", z(f"count({REBOOT})"), WARN,
     "Servers with updates or changes installed that only take effect after a restart (Windows: pending reboot flags, checked every 15 minutes; "
     "Linux: newer kernel installed). Whole estate - the Site and Type filters don't apply. Click for the list.",
     link="/d/cabi-infra?viewPanel=panel-REBOOT&${__url_time_range}")
tile("Updates waiting", z(f"count({UPDATES})"), WARN,
     "Servers where Windows Update (or yum/dnf on Linux) still sees updates not installed, checked every 6 hours. Patching is done with Heimdal - "
     "this is what the server itself still reports as missing. Whole estate. Click for the list.",
     link="/d/cabi-infra?viewPanel=panel-UPDATES&${__url_time_range}")
tile("Sites down", z('count(infra:site_up{site=~"$infra_site"} == 0)'), BAD, "Sites whose gateway (firewall / MX) is not answering: the whole site is unreachable from HQ.")
tile("No data", z(f"count(infra:no_data{{{S}}})"), WARN,
     "Devices in the list with no result at all: probes not loaded yet, a Meraki name that doesn't match the Meraki dashboard, or no address. See the bottom of the tab.")
tile("Alerts off", z(f'count(infra:device_info{{{S}, alerts="no"}})'), steps(None, "#8e8e8e"),
     "Devices shown here but never alerted (alerts=no in the CSV: in maintenance or known noisy).")
tile("Probes running", z('sum(up{job=~"infra-.*"})'), steps(None, "red", 1, "green"),
     "Probe targets Prometheus is running. 0 = the infra-blackbox exporter or the ScrapeConfigs are missing: kubectl -n monitoring get pods -l app=infra-blackbox.", novalue="0")

# ================================================================ Sites + what's down
SITE = 'site=~"$infra_site"'
row("Sites and what's down - at a glance")
multistat("Site gateways", "Each site's firewall / MX. UP = it answers ping (Kenya, Zambia: online in the Meraki dashboard). DOWN = the site is cut off from HQ. "
          "Zambia is shown but never alerts (daily power cuts). Click a site to show only that site.",
          f'infra:site_up{{{SITE}}}', "{{site}}", steps(None, "red", 1, "green"), [{"type": "value", "options": {k: {"text": t, "color": c} for k, (t, c) in UPDOWN.items()}}], h=4)
newline()
GLANCE = (f'(max by (site, device, type, check, instance) (infra:check_up{{{S}, check=~"icmp|meraki|fortiap"}} == 0) and on (device) (infra:device_up == 0))'
          f' or (max by (site, device, type, check, instance) (infra:check_up{{{S}, check!~"icmp|meraki|fortiap"}} == 0) and on (device) (infra:device_up == 1))')
table("What's down right now", "Everything not OK, one line per problem, grouped by site. DOWN = the device doesn't answer (Check = how it was checked). "
      "Up, monitor down = it answers ping but this check fails (Target = exactly what was tested - click to open it). Details and owners in the two sections below.",
      [q("A", f"({GLANCE}) * 0 + on (device) group_left max by (device) (infra:device_state)")],
      {"site": "Site", "device": "Device", "type": "Type", "Value": "State", "check": "Check", "instance": "Target"},
      ["site", "device", "Value", "check", "instance", "type"],
      [ov("Site", [width(110)]), ov("Device", [width(260)]), ov("State", [colour(), vmap(STATE), width(150)]), ov("Check", [width(80)]),
       ov("Target", [width(300), {"id": "links", "value": [{"title": "Open ${__value.raw}", "url": "${__value.raw}", "targetBlank": True}]}])],
      "Everything is up - nothing to look at", sort="Site", h=10)

# ================================================================ Devices down
NOT_STATUS = 'check!~"icmp|meraki|fortiap"'
row("Devices down - not answering ping or offline")
t = table("Devices down", "Devices that don't answer ping (or are offline in Meraki / not connected to their FortiGate). "
          "Behind = the site gateway; if that is down too, start there - the whole site is cut off. Alerts off = shown but never emailed.",
          [q("A", f'max by ({DEVL}, check, instance) (infra:check_up{{{S}, check=~"icmp|meraki|fortiap"}} == 0) and on (device) (infra:device_up == 0)')],
          {**REN, "check": "Checked by"}, ["device", "site", "type", "check", "instance", "criticality", "alerts", "parent"],
          COMMON + [ov("Checked by", [width(95)]), ov("Target", [width(200)])],
          "Nothing down - every device is answering", sort="Site", h=10)
t["id_alias"] = "DOWN"

# ================================================================ Device up, monitor down
row("Device up, monitor down - answers ping but a service check fails")
t = table("Device up, monitor down", "The device answers ping, but a service on it doesn't: the web page (http / https), DNS lookup or a TCP port (e.g. tcp:25 = SMTP) fails. "
          "WhatsUp Gold called this 'up, with monitors down'. Target = exactly what was tested - open it to see the error. "
          "If the same check fails on many devices at once, suspect the network path or a certificate rather than the services.",
          [q("A", f'max by ({DEVL}, check, instance) (infra:check_up{{{S}, {NOT_STATUS}}} == 0) and on (device) (infra:device_up == 1)')],
          {**REN, "check": "Monitor down"}, ["device", "site", "type", "check", "instance", "criticality", "alerts", "parent"],
          COMMON + [ov("Monitor down", [width(110), colour(), {"id": "color", "value": {"mode": "fixed", "fixedColor": "orange"}}]),
                    ov("Target", [width(300), {"id": "links", "value": [{"title": "Open ${__value.raw}", "url": "${__value.raw}", "targetBlank": True}]}])],
          "No monitors down - every device that answers ping passes all its checks", sort="Site", h=10)
t["id_alias"] = "MONITORS"

# ================================================================ Monitoring agent
row("Monitoring agent - servers not sending disk, CPU and memory")
t = table("Servers without a working agent", "Servers that should run the monitoring agent but Prometheus gets nothing from them. Agent = which one: "
          "windows = windows_exporter (install with Deploy-WindowsExporter.ps1 or the PDQ package; list: ./install-infra.sh --agents), "
          "linux = node_exporter (sudo bash install-node-exporter.sh), marklogic / k8s = installed by those setups. "
          "Installed but listed here = the service is stopped or the firewall blocks TCP 9182 / 9100 from 10.10.4.0/24. "
          "Once it reports, its disks and performance are on the Servers tab.",
          [q("A", f"max by (device, site, type, agent, address, notes) (infra:agent_missing{{{S}}} * 0 + on (device) group_left (address, notes) max by (device, address, notes) (infra:device_info))")],
          {**REN, "agent": "Agent"}, ["device", "site", "type", "agent", "address", "notes"],
          COMMON + [ov("Agent", [width(95)]), ov("Address", [width(120)])],
          "Every server that should have an agent is reporting", sort="Site", h=10)
t["id_alias"] = "AGENTS"

# ================================================================ Reboots and updates
row("Servers needing a reboot or updates")
t = table("Reboot needed", "Servers waiting for a restart to finish installing updates or changes. Days up = time since the last restart: "
          "a long uptime with a reboot pending usually means patches are installed but not active. Restart out of hours.",
          [q("A", f"({REBOOT}) * 0 + 1"),
           q("B", f'((time() - max by (instance) (cabi_boot_time_seconds{{job="windows"}})) / 86400 or (time() - max by (instance) (node_boot_time_seconds{{job="linux"}})) / 86400) and on (instance) ({REBOOT})')],
          {"instance": "Server", "Value #B": "Days up"}, ["instance", "Value #B"],
          [ov("Server", [width(220)]), ov("Days up", [{"id": "decimals", "value": 0}, colour(),
              {"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, "green", 30, "orange", 60, "red")}}])],
          "No server is waiting for a reboot", sort="Days up", desc_sort=True, h=10, w=12)
t["id_alias"] = "REBOOT"
t = table("Updates waiting", "Updates each server still reports as not installed. Critical / important = Microsoft's severity for security updates "
          "(the ones Cyber Essentials needs within 14 days). The update list per server is on the Windows tab.",
          [q("A", UPDATES),
           q("B", 'count by (instance) (windows_update_pending_info{job="windows", severity=~"Critical|Important"})')],
          {"instance": "Server", "Value #A": "Updates", "Value #B": "Critical / important"}, ["instance", "Value #A", "Value #B"],
          [ov("Server", [width(220)]), ov("Updates", [{"id": "decimals", "value": 0}]),
           ov("Critical / important", [{"id": "decimals", "value": 0}, {"id": "noValue", "value": "0"}, colour(),
               {"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, "green", 1, "red")}}])],
          "No server has updates waiting", sort="Critical / important", desc_sort=True, h=10, w=12)
t["id_alias"] = "UPDATES"

# ================================================================ All devices
row("All devices")
table("All devices", "Every device in the list. State: OK / Up, monitor down / DOWN. Ping = last round-trip time from the Kubernetes cluster. "
      "Up (7 days) = share of the last 7 days it answered. Checks = what is tested (from infra-devices.csv). Use the column filters to narrow down.",
      [q("A", f"max by ({DEVL}) (infra:device_state{{{S}}})"),
       q("B", f"max by (device) (infra:device_rtt_seconds{{{S}}}) * 1000"),
       q("C", f"avg by (device) (avg_over_time(infra:device_up{{{S}}}[7d])) * 100"),
       q("D", f"max by (device, address, checks, agent, notes) (infra:device_info{{{S}}})"),
       q("E", f"max by (device) (infra:agent_up{{{S}}})")],
      {**REN, "agent": "Agent", "Value #E": "Agent up"},
      ["device", "Value #A", "site", "type", "address", "Value #B", "Value #C", "agent", "Value #E", "checks", "criticality", "alerts", "parent", "notes"],
      COMMON + [ov("Address", [width(120)]), ov("Checks", [width(150)]), ov("Agent", [width(90)]),
                ov("Agent up", [colour(), vmap({"1": ("reporting", "green"), "0": ("NOT answering", "red")}), width(120), {"id": "noValue", "value": "-"}])],
      "No devices - has infra-rules.yaml been applied?", sort="State", desc_sort=True, h=18)

# ================================================================ Trends
row("Response time and availability")
chart("Site gateway response time", "Ping round-trip time from the Kubernetes cluster to each site's gateway. A jump means the site's internet link or the VPN is struggling.",
      'max by (site) (probe_duration_seconds{job="infra-icmp", gateway="yes", site=~"$infra_site"}) * 1000', "{{site}}", "ms", w=12)
chart("Devices down over time", "Devices not answering, per site. A spike across one site = that site's link or switch; across many sites = HQ or the VPN hub.",
      f'sum by (site) (1 - infra:device_up{{{S}, alerts="yes"}})', "{{site}}", "short", w=12)

# ================================================================ No data (collapsed)
nodata = []
table("In the list but no data", "Devices in infra-devices.csv with no ping or Meraki result. Usual reasons: the probes were only just loaded (wait 2 minutes); "
      "a Meraki-only device whose name differs from its name in the Meraki dashboard (fix the name in the CSV); no address. Fix the row and re-run the generator.",
      [q("A", f"max by ({DEVL}, address, checks, notes) (infra:device_info{{{S}}} unless on (device) infra:device_up)")],
      REN, ["device", "site", "type", "address", "checks", "criticality", "notes"], COMMON, "Every device has data", sort="Site", h=10, panel_list=nodata)
row("In the list but no data", collapsed=True, panels=nodata)

HELP = """Every device that **WhatsUp Gold** watched, now checked from the Kubernetes cluster: **ping** every 30 seconds, plus the web, DNS and port checks WhatsUp Gold had, and **Meraki / FortiGate** status for Meraki kit and FortiAPs. The list is `infra-devices.csv` - add a device there (see *How to read this tab*).
Each site has a **gateway** (its firewall / MX). If the gateway stops answering the site is *down* and the devices behind it are not alerted one by one. Servers' CPU, disks and services are on the *Windows* tab; this tab answers **is it there and answering?**

**What is checked.** Every device in `infra-devices.csv` (made from the WhatsUp Gold export, Dec 2026). From the Kubernetes cluster (10.10.4.0/24), every 30 seconds: **icmp** = ping · **http / https** = the web page answers (any reply below 500 counts; internal self-signed certificates accepted) · **dns** = the DC answers a lookup for cabi.org · **tcp:25** etc. = the port accepts a connection · **meraki** = the device is online in the Meraki dashboard · **fortiap** = the FortiAP is connected to its FortiGate.
**State**: OK · *Up, monitor down* (pings, but a web/DNS/port check fails) · DOWN (no ping / offline in Meraki).
**Sites and gateways.** Each site has one gateway (its firewall / MX, `gateway=yes`). If the gateway is down the site is down: one *InfraSiteDown* alert, and nothing for the devices behind it.

**Alerts** (`infra-alerts.yaml`): site down and *critical* devices after 3 minutes (emailed) · *standard* devices after 5 minutes (warnings digest) · *info* devices (access points, iDRACs) dashboard only · check failing after 5 minutes (warning). `alerts=no` in the CSV = shown here, never alerted. Patch window: add a silence in Alertmanager.

**Adding or changing a device** - on the PC edit `C:\\\\scripts\\\\Infra\\\\infra-devices.csv` (one row per device; the comment lines at the top explain the columns), copy it to the master, then:
`cd ~/infra && python3 build_infra_targets.py && ./install-infra.sh --targets`

**Monitoring agent.** Servers with `agent=windows` / `linux` in the CSV should send disks, CPU and memory (Servers tab). *No agent* lists the ones that don't; `./install-infra.sh --agents` writes the Windows names for Deploy-WindowsExporter.ps1. **Service monitors** (`service:<name>` in Checks) come from windows_exporter: a stopped service shows under *Device up, monitor down*; the alert is *WindowsCriticalServiceStopped*.

**Server health** (CPU, disks, Windows services) is on the Windows tab; FortiGate/FortiSwitch detail on the Network tab; Meraki VPNs on the Meraki tab."""
row("How to read this tab", collapsed=True, panels=[{"id": nid(), "type": "text", "title": "", "gridPos": {"x": 0, "y": Yp[0] + 1, "w": 24, "h": 11},
                                                     "options": {"mode": "markdown", "content": HELP}}])

# the "Down" / "Up, monitor down" tiles link to their tables
ids = {}
for p in P:
    if p.get("id_alias"): ids[p.pop("id_alias")] = p["id"]
for p in P:
    for l in p.get("fieldConfig", {}).get("defaults", {}).get("links", []) or []:
        for k, v in ids.items(): l["url"] = l["url"].replace(f"panel-{k}", f"panel-{v}")


def var(name, label, metric_label, query=None):
    query = query or f"label_values(infra:device_info, {metric_label})"
    return {"name": name, "label": label, "type": "query", "datasource": PROM, "query": {"query": query, "refId": name},
            "definition": query, "refresh": 2, "includeAll": True, "multi": True, "allValue": ".*",
            "current": {"selected": True, "text": ["All"], "value": ["$__all"]}, "sort": 1}


dash = {"uid": "cabi-infra", "title": "Infrastructure", "tags": ["cabi", "network", "infrastructure", "noc"],
        "description": "Every server, switch, firewall and access point: ping, web, DNS and port checks per site. Replaces WhatsUp Gold.",
        "timezone": "browser", "schemaVersion": 39, "version": 1, "editable": True, "refresh": "1m", "time": {"from": "now-24h", "to": "now"},
        "links": [{"title": "NOC", "url": "/d/cabi-hub-noc", "type": "link"}],
        "templating": {"list": [var("infra_site", "Site", "site"), var("infra_type", "Type", "type"), var("infra_crit", "Criticality", "criticality")]},
        "annotations": {"list": []}, "panels": P}
json.dump(dash, open("infra-dashboard.json", "w"), indent=2, ensure_ascii=False)
print(len(P), "panels written to infra-dashboard.json")

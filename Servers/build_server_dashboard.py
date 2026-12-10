#!/usr/bin/env python3
"""Builds server-estate-dashboard.json (uid cabi-servers111) from the metrics pushed by server-estate.py (job="servers").
   python3 build_server_dashboard.py  ->  server-estate-dashboard.json   (import into folder '3. Infrastructure')"""
import json

DS = {"type": "prometheus", "uid": "${datasource}"}
P, NID = [], [1]


def pid():
    NID[0] += 1
    return NID[0]


def tgt(expr, ref='A', legend='', table=False):
    t = {"refId": ref, "datasource": DS, "expr": expr, "instant": True, "range": False, "legendFormat": legend}
    if table: t["format"] = "table"
    return t


def text(md, x, y, w, h): P.append({"id": pid(), "type": "text", "title": "", "gridPos": {"x": x, "y": y, "w": w, "h": h}, "options": {"mode": "markdown", "content": md}})


def row(title, y): P.append({"id": pid(), "type": "row", "title": title, "collapsed": False, "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []})


def gt(*pairs):
    s = [{"color": pairs[0], "value": None}]
    for i in range(2, len(pairs), 2): s.append({"color": pairs[i], "value": pairs[i + 1]})
    return s


def stat(title, expr, x, y, w=3, h=4, desc='', steps=None, unit='none', novalue='0'):
    P.append({"id": pid(), "type": "stat", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": [tgt(expr)],
              "fieldConfig": {"defaults": {"unit": unit, "decimals": 0, "noValue": novalue, "color": {"mode": "thresholds"},
                                           "thresholds": {"mode": "absolute", "steps": steps or gt('blue', 0)}}, "overrides": []},
              "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}, "colorMode": "background", "graphMode": "none",
                          "justifyMode": "center", "textMode": "value", "orientation": "auto", "wideLayout": True, "showPercentChange": False}})


def bars(title, expr, legend, x, y, w, h, desc='', color='blue', overrides=None, sort=True):
    P.append({"id": pid(), "type": "bargauge", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": [tgt(f'sort_desc({expr})' if sort else expr, legend=legend)],
              "fieldConfig": {"defaults": {"decimals": 0, "min": 0, "color": {"mode": "fixed", "fixedColor": color}}, "overrides": overrides or []},
              "options": {"orientation": "horizontal", "displayMode": "basic", "showUnfilled": True, "valueMode": "color", "namePlacement": "left",
                          "sizing": "manual", "minVizHeight": 16, "maxVizHeight": 24, "text": {"titleSize": 12, "valueSize": 13},
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})


def col(name, c): return {"matcher": {"id": "byName", "options": name}, "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]}
def rx(pat, c): return {"matcher": {"id": "byRegexp", "options": pat}, "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]}


def pie(title, expr, legend, x, y, w, desc, overrides, h=9, place="right"):
    P.append({"id": pid(), "type": "piechart", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": [tgt(expr, legend=legend)],
              "fieldConfig": {"defaults": {"decimals": 0, "color": {"mode": "palette-classic"}}, "overrides": overrides},
              "options": {"pieType": "donut", "displayLabels": ["value"], "tooltip": {"mode": "single"},
                          "legend": {"showLegend": True, "displayMode": "table" if place == "right" else "list", "placement": place,
                                     "values": ["value", "percent"] if place == "right" else ["value"]},
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})


SRC = [("ad", "AD"), ("pdq", "PDQ"), ("xensam", "Xensam"), ("trend", "Trend"), ("heimdal", "Heimdal"), ("wexp", "win_exp"), ("wug", "WUG"),
       ("vcenter", "vCenter"), ("hyperv", "Hyper-V"), ("azure", "Azure"), ("linux", "Linux list"), ("nessus", "Nessus")]
RENAME = {"hostname": "Server", "status": "Status", "platform": "Platform", "hypervisor": "Host", "power": "Power", "location": "Location", "os_name": "OS",
          "os_support": "Support", "os_eos": "Support ends", "agent_trend": "Trend", "agent_heimdal": "Heimdal", "agent_monitoring": "Monitoring",
          "agents_gap": "Agent gap", "missing_updates": "Missing updates", "nessus": "Nessus", "os_state": "OS / patch problem", "actions": "Actions",
          "priority": "Priority", "issues": "Issues", "sources": "Seen by", "model": "Model", "serial": "Serial", "purchased": "Bought", "os": "OS (raw)",
          "Value #A": "Last seen", "Value #B": "Age (yrs)", **{s: f"in {n}" for s, n in SRC}}
AGENT_MAP = [{"type": "value", "options": {"ok": {"text": "OK", "color": "green", "index": 0}, "silent": {"text": "Silent/down", "color": "orange", "index": 1},
                                           "missing": {"text": "MISSING", "color": "red", "index": 2}, "unknown": {"text": "?", "color": "text", "index": 3},
                                           "n/a": {"text": "n/a", "color": "text", "index": 4}}}]


def server_table(title, sel, x, y, w, h, desc, cols, sort="Server"):
    sels = sel if isinstance(sel, list) else [sel]
    q = lambda metric: '(' + ' or '.join(f'{metric}{{{s}}}' for s in sels) + ')'
    P.append({"id": pid(), "type": "table", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": [tgt(f'{q("server_device_last_seen_timestamp")} * 1000', 'A', table=True), tgt(q("server_device_age_years"), 'B', table=True)],
              "transformations": [{"id": "merge", "options": {}},
                                  {"id": "organize", "options": {"excludeByName": {"Time": True, "id": True, "job": True, "instance": True},
                                                                 "indexByName": {k: i for i, k in enumerate(cols)}, "renameByName": RENAME}},
                                  {"id": "filterFieldsByName", "options": {"include": {"names": [RENAME.get(k, k) for k in cols]}}}],
              "fieldConfig": {"defaults": {"custom": {"align": "left", "filterable": True, "inspect": True}, "noValue": ""},
                              "overrides": [
                  {"matcher": {"id": "byName", "options": "Last seen"}, "properties": [{"id": "unit", "value": "dateTimeFromNow"}, {"id": "custom.width", "value": 110}]},
                  {"matcher": {"id": "byName", "options": "Age (yrs)"}, "properties": [{"id": "decimals", "value": 1}, {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                      {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": "green", "value": None}, {"color": "orange", "value": 4}, {"color": "red", "value": 5}]}}]},
                  {"matcher": {"id": "byRegexp", "options": "^(Trend|Heimdal|Monitoring)$"}, "properties": [{"id": "mappings", "value": AGENT_MAP}, {"id": "custom.width", "value": 100},
                      {"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}}, {"id": "custom.align", "value": "center"}]},
                  {"matcher": {"id": "byName", "options": "Status"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}}, {"id": "custom.width", "value": 100},
                      {"id": "mappings", "value": [{"type": "value", "options": {"Active": {"color": "green", "index": 0}, "Stale": {"color": "orange", "index": 1}, "Dormant": {"color": "red", "index": 2},
                                                                                  "Powered off": {"color": "purple", "index": 3}, "Not seen": {"color": "dark-red", "index": 4}}}]}]},
                  {"matcher": {"id": "byName", "options": "Support"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-text"}},
                      {"id": "mappings", "value": [{"type": "value", "options": {"Supported": {"color": "green", "index": 0}, "OUT OF SUPPORT": {"color": "red", "index": 1}}}]}]},
                  {"matcher": {"id": "byName", "options": "Priority"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
                      {"id": "custom.width", "value": 70}, {"id": "custom.align", "value": "center"},
                      {"id": "mappings", "value": [{"type": "value", "options": {"P1": {"color": "red", "index": 0}, "P2": {"color": "orange", "index": 1},
                                                                                  "P3": {"color": "yellow", "index": 2}, "P4": {"color": "blue", "index": 3}}}]}]},
                  {"matcher": {"id": "byName", "options": "OS / patch problem"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}}, {"id": "custom.width", "value": 210},
                      {"id": "mappings", "value": [{"type": "value", "options": {"Compliant": {"color": "green", "index": 0}, "Unsupported OS": {"color": "dark-red", "index": 1},
                          "Updates over 14 days": {"color": "red", "index": 2}, "Updates due (under 14 days)": {"color": "yellow", "index": 3}, "Reboot pending": {"color": "orange", "index": 4},
                          "Support ends within 6 months": {"color": "blue", "index": 5}}}]}]},
                  {"matcher": {"id": "byRegexp", "options": "^in .*"}, "properties": [{"id": "custom.width", "value": 75}, {"id": "custom.align", "value": "center"},
                      {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                      {"id": "mappings", "value": [{"type": "value", "options": {"yes": {"text": "✓", "color": "green", "index": 0}, "no": {"text": "✗", "color": "red", "index": 1}}}]}]},
                  {"matcher": {"id": "byName", "options": "Actions"}, "properties": [{"id": "custom.width", "value": 520}]}]},
              "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": True, "reducer": ["count"], "countRows": True, "fields": ""},
                          "sortBy": [{"displayName": sort, "desc": False}]}})


F = 'status=~"${status:regex}",location=~"${location:regex}",platform=~"${platform:regex}"'
ACT = 'status="Active",location=~"${location:regex}",platform=~"${platform:regex}"'
TRUTH = 'scalar(max(server_devices{status="Active"}))'

# ------------------------------------------------------------------ Heimdal patching section (metrics from heimdal-metrics.py, job="heimdal")
def heimdal_section(y, typ, noun):
    """Adds a 'Heimdal patching' row for one Heimdal machine type (Server / Workstation). Returns the new y."""
    def hstat(title, expr, x, w, desc, steps, unit='none', decimals=0, link=True):
        P.append({"id": pid(), "type": "stat", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": 4},
                  "targets": [{"refId": "A", "datasource": DS, "expr": expr, "instant": True, "range": False}],
                  "fieldConfig": {"defaults": {"unit": unit, "decimals": decimals, "noValue": "No data", "color": {"mode": "thresholds"},
                                               "thresholds": {"mode": "absolute", "steps": steps},
                                               "links": [{"title": "Heimdal Patching dashboard", "url": f"/d/cabi-heimdal?var-type={typ}"}] if link else []}, "overrides": []},
                  "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}, "colorMode": "background", "graphMode": "none",
                              "justifyMode": "center", "textMode": "value", "orientation": "auto", "wideLayout": True, "showPercentChange": False}})

    def st(*p):
        s = [{"color": p[0], "value": None}]
        for i in range(2, len(p), 2): s.append({"color": p[i], "value": p[i + 1]})
        return s
    T = f'type="{typ}"'
    row(f"Heimdal patching - Microsoft updates on {noun} (detail: Heimdal Patching dashboard)", y); y += 1
    hstat(f"{noun.capitalize()} in Heimdal (checked in 14d)", f'sum(heimdal_endpoints_active{{{T}}})', 0, 4,
          f"{noun.capitalize()} with the Heimdal agent that checked in within 14 days ({typ} in Heimdal).", st('blue', 0))
    hstat("Patch compliance (14-day rule)", f'100 * sum(heimdal_endpoints_compliant{{{T}}}) / sum(heimdal_endpoints_active{{{T}}})', 4, 4,
          "No critical/important update (or security update with CVSS 7+) missing for more than 14 days. Target 98%+.", st('red', 0, 'orange', 90, 'green', 98), unit='percent')
    hstat("Critical/important > 14 days", f'sum(heimdal_endpoints_by_state{{{T},state="Critical/Important missing > 14 days"}}) or vector(0)', 8, 4,
          "Checked-in endpoints over the Cyber Essentials 14-day limit.", st('green', 0, 'red', 1))
    hstat("Fully patched", f'sum(heimdal_endpoints_fully_patched{{{T}}})', 12, 4, "Nothing missing at all.", st('green', 0))
    hstat("Heimdal agent quiet 14d+", f'sum(heimdal_endpoints{{{T}}}) - sum(heimdal_endpoints_active{{{T}}})', 16, 4,
          "In Heimdal but no check-in for 14+ days - switched off, broken agent, or gone (remove it from Heimdal).", st('green', 0, 'orange', 1))
    hstat("Median days to patch", f'max(heimdal_days_to_patch_by_type{{{T}}})', 20, 4,
          "Patch Tuesday of the update's month to install, for this machine type.", st('green', 0, 'orange', 7, 'red', 14), unit='d', decimals=1)
    y += 4
    P.append({"id": pid(), "type": "piechart", "title": f"{noun.capitalize()} by Heimdal patch state", "datasource": DS, "gridPos": {"x": 0, "y": y, "w": 6, "h": 10},
              "targets": [{"refId": "A", "datasource": DS, "expr": f'sum by (state) (heimdal_endpoints_by_state{{{T}}})', "instant": True, "range": False, "legendFormat": "{{state}}"}],
              "fieldConfig": {"defaults": {"decimals": 0, "color": {"mode": "palette-classic"}}, "overrides": [
                  {"matcher": {"id": "byName", "options": n}, "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]} for n, c in
                  (("Fully patched", "green"), ("Only non-critical missing", "light-green"), ("Install failures", "orange"), ("Critical/Important due (< 14 days)", "yellow"),
                   ("Critical/Important missing > 14 days", "red"), ("Not checked in", "purple"))]},
              "options": {"pieType": "donut", "displayLabels": ["value"], "tooltip": {"mode": "single"},
                          "legend": {"showLegend": True, "displayMode": "list", "placement": "bottom", "values": ["value"]},
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})
    P.append({"id": pid(), "type": "bargauge", "title": "Compliance by Heimdal policy", "datasource": DS, "gridPos": {"x": 6, "y": y, "w": 6, "h": 10},
              "description": "Checked-in endpoints per Heimdal group policy meeting the 14-day rule.",
              "targets": [{"refId": "A", "datasource": DS, "expr": f'sort(100 * sum by (policy) (heimdal_policy_compliant{{{T}}}) / sum by (policy) (heimdal_policy_endpoints{{{T}}}))',
                           "instant": True, "range": False, "legendFormat": "{{policy}}"}],
              "fieldConfig": {"defaults": {"unit": "percent", "decimals": 0, "min": 0, "max": 100, "color": {"mode": "thresholds"},
                                           "thresholds": {"mode": "absolute", "steps": st('red', 0, 'orange', 90, 'green', 98)}}, "overrides": []},
              "options": {"orientation": "horizontal", "displayMode": "basic", "showUnfilled": True, "valueMode": "color", "namePlacement": "left", "sizing": "manual",
                          "minVizHeight": 16, "maxVizHeight": 24, "text": {"titleSize": 12, "valueSize": 13}, "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})
    LB = f'+ on (host, type) group_left (policy, state) (0 * heimdal_endpoint_last_seen_timestamp{{{T},state!="Fully patched"}})'
    q = lambda e, r: {"refId": r, "datasource": DS, "expr": e, "instant": True, "range": False, "format": "table"}
    P.append({"id": pid(), "type": "table", "title": f"{noun.capitalize()} not fully patched (Heimdal) - worst first", "datasource": DS,
              "gridPos": {"x": 12, "y": y, "w": 12, "h": 10},
              "description": "From Heimdal. Fix: Heimdal > Patch & Asset Management > deploy the missing updates and reboot; 'Not checked in' = agent quiet 14+ days.",
              "targets": [q(f'heimdal_endpoint_last_seen_timestamp{{{T},state!="Fully patched"}} * 1000', 'A'), q(f'heimdal_endpoint_missing_critical {LB}', 'B'),
                          q(f'heimdal_endpoint_oldest_missing_days {LB}', 'C'), q(f'heimdal_endpoint_missing_other {LB}', 'D')],
              "transformations": [{"id": "merge", "options": {}},
                                  {"id": "organize", "options": {"excludeByName": {"Time": True, "job": True, "instance": True},
                                                                 "renameByName": {"host": "Hostname", "policy": "Heimdal policy", "state": "Heimdal state", "Value #A": "Last check-in",
                                                                                  "Value #B": "Crit/Imp missing", "Value #C": "Oldest (days)", "Value #D": "Other missing"},
                                                                 "indexByName": {"state": 0, "host": 1, "policy": 2, "Value #B": 3, "Value #C": 4, "Value #D": 5, "Value #A": 6}}},
                                  {"id": "filterFieldsByName", "options": {"include": {"names": ["Heimdal state", "Hostname", "Heimdal policy", "Crit/Imp missing", "Oldest (days)",
                                                                                                  "Other missing", "Last check-in"]}}}],
              "fieldConfig": {"defaults": {"custom": {"align": "left", "filterable": True}, "noValue": ""}, "overrides": [
                  {"matcher": {"id": "byName", "options": "Heimdal state"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
                      {"id": "custom.width", "value": 240}, {"id": "mappings", "value": [{"type": "value", "options": {
                          "Only non-critical missing": {"color": "light-green", "index": 0}, "Install failures": {"color": "orange", "index": 1},
                          "Critical/Important due (< 14 days)": {"color": "yellow", "index": 2}, "Critical/Important missing > 14 days": {"color": "red", "index": 3},
                          "Not checked in": {"color": "purple", "index": 4}}}]}]},
                  {"matcher": {"id": "byName", "options": "Last check-in"}, "properties": [{"id": "unit", "value": "dateTimeFromNow"}]},
                  {"matcher": {"id": "byName", "options": "Oldest (days)"}, "properties": [{"id": "decimals", "value": 0}, {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                      {"id": "thresholds", "value": {"mode": "absolute", "steps": st('green', 0, 'orange', 7, 'red', 15)}}]}]},
              "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": True, "reducer": ["count"], "countRows": True, "fields": ""},
                          "sortBy": [{"displayName": "Oldest (days)", "desc": True}]}})
    return y + 10


y = 0
text("### CABI server estate - one list from every tool\n"
     "Every server known to **AD, PDQ, Xensam, Trend, Heimdal, windows_exporter, vCenter, Hyper-V, Azure** and the Linux list (WhatsUp Gold and Nessus add detail but never create a server). "
     "Joined on hostname (and serial for physical servers). **Active** = something saw it in the last 14 days; **Powered off** = the hypervisor says it is off. "
     "Every server needs **Trend**, **Heimdal** (patching) and **monitoring** (windows_exporter or WhatsUp Gold), a **supported OS**, and **critical/important updates within 14 days** (Cyber Essentials). "
     "Full list: table menu > Inspect > Data > Download CSV.", 0, y, 24, 3)
y += 3
# Row 1 - the estate: how many, and how many are dead weight
stat("Servers in use", 'max(server_devices{status="Active"})', 0, y, w=6, desc="Seen by at least one tool in the last 14 days.")
stat("Servers with all agents", 'max(server_required_all_ok)', 6, y, w=6, steps=gt('green', 0), novalue='No data', desc="Trend, Heimdal and monitoring all reporting.")
stat("Powered off", 'max(server_devices{status="Powered off"})', 12, y, w=6, steps=gt('green', 0, 'purple', 1), desc="VMs the hypervisor says are off - decommission or document.")
stat("Not seen for 60+ days", 'max(server_devices{status=~"Dormant|Not seen"})', 18, y, w=6, steps=gt('green', 0, 'orange', 1), desc="In AD / a list but nothing has seen them - stale records?")
y += 4
# Row 2 - compliance / risk (Cyber Essentials)
stat("Agent compliance", f'100 * max(server_required_all_ok) / {TRUTH}', 0, y, w=6, unit='percent', steps=gt('red', 0, 'orange', 90, 'green', 98), novalue='No data', desc="Servers in use with every required agent. Target 98%+.")
stat("Unsupported OS", 'max(server_os_compliance{state="Unsupported OS"})', 6, y, w=6, steps=gt('green', 0, 'red', 1), desc="No vendor security updates - upgrade, migrate or isolate (Cyber Essentials).")
stat("Updates overdue (14+ days)", 'max(server_os_compliance{state="Updates over 14 days"})', 12, y, w=6, steps=gt('green', 0, 'red', 1),
     desc="Servers with critical/important updates missing for more than 14 days (Heimdal / Windows Update) - Cyber Essentials automatic fail.")
stat("Missing updates (total)", 'max(server_missing_updates_total)', 18, y, w=6, steps=gt('green', 0, 'orange', 1, 'red', 50), desc="Total outstanding updates across those servers.")
y += 4

row("Required agents - every server needs Trend, Heimdal and monitoring", y); y += 1
pie("Agent variance - what each server is missing", 'server_agent_combo', '{{combo}}', 0, y, 9,
    "Every server in use, split by its gap combination. ESXi hosts count as OK for Trend/Heimdal (agents can't be installed).",
    [col("All agents OK", "green"), rx("^No Trend$", "red"), rx("^No Heimdal$", "purple"), rx("^No Monitoring$", "orange"), rx(".*silent.*", "yellow"), rx("^No .*/.*", "dark-red")])
for i, ag in enumerate(("Trend", "Heimdal", "Monitoring")):
    pie(ag, f'server_required_agent{{agent="{ag}",state!~"unknown|n/a"}}', '{{state}}', 9 + 3 * i, y, 3,
        f"{ag} on servers in use: ok, silent (in the console but quiet 7d+ / monitoring down), missing.", [col("ok", "green"), col("silent", "orange"), col("missing", "red")], place="bottom")
P.append({"id": pid(), "type": "table", "title": "In one console, missing from another", "datasource": DS, "gridPos": {"x": 18, "y": y, "w": 6, "h": 9},
          "targets": [tgt('server_agent_variance', table=True)],
          "transformations": [{"id": "organize", "options": {"excludeByName": {"Time": True, "job": True, "instance": True}, "indexByName": {"has": 0, "lacks": 1, "Value": 2},
                                                             "renameByName": {"has": "In", "lacks": "Missing from", "Value": "Servers"}}},
                              {"id": "sortBy", "options": {"sort": [{"field": "Servers", "desc": True}]}}],
          "fieldConfig": {"defaults": {"custom": {"align": "left"}, "decimals": 0}, "overrides": [
              {"matcher": {"id": "byName", "options": "Servers"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
                  {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": "green", "value": None}, {"color": "orange", "value": 1}, {"color": "red", "value": 5}]}}]}]},
          "options": {"showHeader": True, "cellHeight": "sm"}})
y += 9
server_table("Servers missing an agent (or with one silent / down)", f'{ACT},agents_gap!=""', 0, y, 24, 9,
             "Filter the Trend / Heimdal / Monitoring column to work one agent at a time.",
             ["hostname", "location", "platform", "os_name", "Value #A", "agent_trend", "agent_heimdal", "agent_monitoring", "agents_gap", "sources"])
y += 9

row("Where the tools disagree", y); y += 1
P.append({"id": pid(), "type": "bargauge", "title": "Servers each tool sees vs the real number (in use)", "datasource": DS, "gridPos": {"x": 0, "y": y, "w": 12, "h": 11},
          "targets": [tgt('label_replace(max(server_devices{status="Active"}), "source", "IN USE (all tools)", "", "")', 'A', '{{source}}'),
                      tgt('sort_desc(server_source_servers_active)', 'B', '{{source}}')],
          "fieldConfig": {"defaults": {"decimals": 0, "min": 0, "color": {"mode": "fixed", "fixedColor": "blue"}},
                          "overrides": [col("IN USE (all tools)", "green")]},
          "options": {"orientation": "horizontal", "displayMode": "basic", "showUnfilled": True, "valueMode": "color", "namePlacement": "left", "sizing": "manual",
                      "minVizHeight": 16, "maxVizHeight": 24, "text": {"titleSize": 12, "valueSize": 14}, "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})
P.append({"id": pid(), "type": "table", "title": "The numbers side by side", "datasource": DS, "gridPos": {"x": 12, "y": y, "w": 12, "h": 11},
          "description": "Records = everything the tool holds (desktops, network devices, old records included). Sees = servers in use it knows. Short by = servers in use it does not know.",
          "targets": [tgt('server_source_records', 'A', table=True), tgt('server_source_servers_active', 'B', table=True),
                      tgt('server_source_missing_active', 'C', table=True), tgt(f'100 * server_source_servers_active / {TRUTH}', 'D', table=True)],
          "transformations": [{"id": "merge", "options": {}},
                              {"id": "organize", "options": {"excludeByName": {"Time": True, "job": True, "instance": True},
                                                             "indexByName": {"source": 0, "Value #A": 1, "Value #B": 2, "Value #C": 3, "Value #D": 4},
                                                             "renameByName": {"source": "Tool", "Value #A": "Records held", "Value #B": "Sees (in use)", "Value #C": "Short by", "Value #D": "Coverage"}}},
                              {"id": "sortBy", "options": {"sort": [{"field": "Short by", "desc": True}]}}],
          "fieldConfig": {"defaults": {"custom": {"align": "center"}, "decimals": 0}, "overrides": [
              {"matcher": {"id": "byName", "options": "Coverage"}, "properties": [{"id": "unit", "value": "percent"}, {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                  {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": "red", "value": None}, {"color": "orange", "value": 80}, {"color": "green", "value": 95}]}}]},
              {"matcher": {"id": "byName", "options": "Tool"}, "properties": [{"id": "custom.align", "value": "left"}]}]},
          "options": {"showHeader": True, "cellHeight": "sm"}})
y += 11

row("Operating system and patching (Cyber Essentials: supported OS, updates within 14 days)", y); y += 1
pie("Servers by OS / patch state", 'server_os_compliance', '{{state}}', 0, y, 8, "Each server in use counted once, by its most serious problem.",
    [col("Compliant", "green"), col("Unsupported OS", "dark-red"), col("Updates over 14 days", "red"), col("Updates due (under 14 days)", "yellow"),
     col("Reboot pending", "orange"), col("Support ends within 6 months", "blue"), col("Unknown OS - check", "text")], h=10)
bars("Operating systems - supported?", 'server_by_os', '{{os}}', 8, y, 8, 10, desc="'- no' = past end of support. Windows Server 2016 ends 12 Jan 2027.",
     color='text', overrides=[rx(".* - yes$", "green"), rx(".* - no$", "red")])
bars("Platform", 'server_by_platform', '{{platform}}', 16, y, 8, 5, color='purple')
bars("Location", 'server_by_location', '{{location}}', 16, y + 5, 8, 5, color='blue')
y += 10
server_table("Servers not compliant on OS or patching", f'{ACT},os_state!~"Compliant|"', 0, y, 24, 9,
             "Missing updates = critical/important updates not installed (Heimdal, or Windows Update via windows_exporter). Nessus = latest scan.",
             ["os_state", "hostname", "location", "platform", "os_name", "os_support", "os_eos", "missing_updates", "nessus", "Value #A"], sort="OS / patch problem")
y += 9

y = heimdal_section(y, "Server", "servers")

row("Helpdesk / ops worklist", y); y += 1
text("""### How to fix
- **Install Trend agent** - Trend Vision One > Endpoint Inventory > Agent installer (server package), or deploy with PDQ. Linux: the Linux installer script.
- **Install Heimdal agent** - Heimdal Dashboard > Guide > agent installer (MSI with the customer key), deploy via PDQ / GPO; check it appears in Active Clients.
- **Add monitoring** - Windows: run `Deploy-WindowsExporter.ps1 -ComputerName <server>` (adds it to Prometheus); or add the device to WhatsUp Gold (My Network). Linux / appliances: WhatsUp Gold.
- **Monitoring down / agent silent** - check the server is up; restart the windows_exporter / Trend / Heimdal service; firewall from 10.10.4.0/24 for windows_exporter.
- **Critical/important updates** - Heimdal > Patch & Asset Management > deploy the missing updates (or Windows Update), reboot in the change window. Over 14 days = Cyber Essentials fail.
- **Known-exploited vulnerability** - see the Nessus finding (KEV dashboard); patch or mitigate first.
- **Unsupported OS / support ending** - raise a change: in-place upgrade or migrate the role to Server 2022/2025 (Ubuntu 24.04 / RHEL 9); until then isolate it.
- **Not scanned by Nessus** - add the server's subnet / host to a Nessus scan.
- **Powered off / not seen** - confirm with the owner; decommission: remove from AD, Trend, Heimdal, PDQ, monitoring and backups, delete the VM.
- **Hardware over 5 years** - add to the hardware refresh plan.""", 0, y, 9, 14)
for i, (pr, c) in enumerate((("P1", "red"), ("P2", "orange"), ("P3", "yellow"), ("P4", "blue"))):
    stat(f"{pr} servers", f'max(server_by_priority{{priority="{pr}"}})', 9 + [0, 4, 8, 12][i], y, w=[4, 4, 4, 3][i], steps=[{"color": c, "value": None}])
bars("Actions to do (servers)", 'server_helpdesk_action', '{{priority}}  {{action}}', 9, y + 4, 15, 10, color='orange')
y += 14
server_table("Server worklist - P1 first", f'{F},priority!=""', 0, y, 24, 12, "Every server that needs something doing.",
             ["priority", "hostname", "location", "platform", "os_name", "status", "Value #A", "actions", "agent_trend", "agent_heimdal", "agent_monitoring", "missing_updates"],
             sort="Priority")
y += 12

row("All servers", y); y += 1
server_table("All servers - search box matches name", [f'{F},hostname=~"(?i).*${{search}}.*"'], 0, y, 24, 14, "Every server; ✓/✗ = known to that tool.",
             ["hostname", "status", "location", "platform", "hypervisor", "power", "os_name", "os_support", "Value #A", "Value #B", "agent_trend", "agent_heimdal",
              "agent_monitoring", "missing_updates", "nessus"] + [s for s, _ in SRC] + ["model", "serial", "purchased"])
y += 14
P.append({"id": pid(), "type": "table", "title": "Feed status", "datasource": DS, "gridPos": {"x": 0, "y": y, "w": 8, "h": 8},
          "targets": [tgt('server_section_ok', table=True)],
          "transformations": [{"id": "organize", "options": {"excludeByName": {"Time": True, "job": True, "instance": True}, "renameByName": {"section": "Source", "Value": "Status"}}}],
          "fieldConfig": {"defaults": {"custom": {"align": "left"}}, "overrides": [{"matcher": {"id": "byName", "options": "Status"}, "properties": [
              {"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
              {"id": "mappings", "value": [{"type": "value", "options": {"1": {"text": "OK", "color": "green"}, "0": {"text": "Failed / not set up", "color": "red"}}}]}]}]},
          "options": {"showHeader": True, "cellHeight": "sm"}})
stat("Last run", 'time() - max(server_collector_last_run_timestamp)', 8, y, w=4, h=8, unit='dtdurations', novalue='never', steps=gt('green', 0, 'orange', 7200, 'red', 21600))
text("**Tuning** (servers.env): `SERVER_ACTIVE_DAYS` (14), `SERVER_DORMANT_DAYS` (60), `SERVER_REQUIRED` (trend,heimdal,monitoring), `NESSUS_REQUIRED` (yes), "
     "`SERVER_REPLACE_YEARS` (5), `SERVER_EOS_EXTRA` (\"regex=YYYY-MM-DD;...\" for other OSes), `PROM_URL`.", 12, y, 12, 8)

var = lambda name, label, q: {"name": name, "label": label, "type": "query", "datasource": DS, "query": {"query": q, "refId": "v"}, "definition": q, "refresh": 2,
                              "includeAll": True, "multi": True, "allValue": ".*", "sort": 1, "current": {"selected": True, "text": ["All"], "value": ["$__all"]}}
dash = {"uid": "cabi-servers111", "title": "CABI Server Estate", "tags": ["cabi", "servers", "assets"], "timezone": "browser", "schemaVersion": 39, "version": 1, "editable": True,
        "refresh": "30m", "time": {"from": "now-24h", "to": "now"},
        "links": [{"title": "Laptop Estate", "url": "/d/cabi-laptops", "type": "link"}, {"title": "Heimdal Patching", "url": "/d/cabi-heimdal", "type": "link"}, {"title": "Cyber Essentials", "url": "/d/cabi-cyber-essentials", "type": "link"},
                  {"title": "Windows Server Health", "url": "/d/cabi-windows", "type": "link"}, {"title": "VMware", "url": "/d/cabi-vmware", "type": "link"}],
        "templating": {"list": [{"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus", "current": {}, "hide": 2},
                                var("status", "Status", "label_values(server_device_last_seen_timestamp, status)"),
                                var("location", "Location", "label_values(server_device_last_seen_timestamp, location)"),
                                var("platform", "Platform", "label_values(server_device_last_seen_timestamp, platform)"),
                                {"name": "search", "label": "Search", "type": "textbox", "query": "", "current": {"text": "", "value": ""}}]},
        "panels": P}
json.dump(dash, open('server-estate-dashboard.json', 'w'), indent=2, ensure_ascii=False)
print(len(P), 'panels written to server-estate-dashboard.json')

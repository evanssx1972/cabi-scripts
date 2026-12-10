#!/usr/bin/env python3
"""Builds laptop-estate-dashboard.json (Grafana, uid cabi-laptops) from the metrics pushed by laptop-estate.py (job="laptops").
   python3 build_laptop_dashboard.py  ->  laptop-estate-dashboard.json   (import into folder '3. Infrastructure')"""
import json

DS = {"type": "prometheus", "uid": "${datasource}"}
P, NEXT = [], [1]


def pid():
    NEXT[0] += 1
    return NEXT[0]


def tgt(expr, ref='A', legend='', table=False):
    t = {"refId": ref, "datasource": DS, "expr": expr, "instant": True, "range": False, "legendFormat": legend}
    if table: t["format"] = "table"
    return t


def text(content, x, y, w, h, title=''):
    P.append({"id": pid(), "type": "text", "title": title, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "options": {"mode": "markdown", "content": content}})


def row(title, y):
    P.append({"id": pid(), "type": "row", "title": title, "collapsed": False, "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []})


def stat(title, expr, x, y, w=3, h=4, desc='', steps=None, unit='none', novalue='0', link=None):
    p = {"id": pid(), "type": "stat", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
         "targets": [tgt(expr)],
         "fieldConfig": {"defaults": {"unit": unit, "decimals": 0, "noValue": novalue, "color": {"mode": "thresholds"},
                                      "thresholds": {"mode": "absolute", "steps": steps or [{"color": "blue", "value": None}]}}, "overrides": []},
         "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}, "colorMode": "background", "graphMode": "none",
                     "justifyMode": "center", "textMode": "value", "orientation": "auto", "wideLayout": True, "showPercentChange": False}}
    if link: p["links"] = [{"title": link[0], "url": link[1]}]
    P.append(p)


def gt(*pairs):  # thresholds: gt('green', 0, 'orange', 1, 'red', 10)
    steps = [{"color": pairs[0], "value": None}]
    for i in range(2, len(pairs), 2): steps.append({"color": pairs[i], "value": pairs[i + 1]})
    return steps


def bars(title, expr, legend, x, y, w, h, desc='', color='blue', unit='none'):
    P.append({"id": pid(), "type": "bargauge", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": [tgt(f'sort_desc({expr})', legend=legend)],
              "fieldConfig": {"defaults": {"unit": unit, "decimals": 0, "min": 0, "color": {"mode": "fixed", "fixedColor": color},
                                           "thresholds": {"mode": "absolute", "steps": [{"color": color, "value": None}]}}, "overrides": []},
              "options": {"orientation": "horizontal", "displayMode": "gradient", "showUnfilled": True, "valueMode": "color", "namePlacement": "left",
                          "sizing": "manual", "minVizHeight": 16, "maxVizHeight": 24, "text": {"titleSize": 12, "valueSize": 13},
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})


def barchart(title, expr, xfield, x, y, w, h, desc='', color='blue'):
    P.append({"id": pid(), "type": "barchart", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": [tgt(expr, table=True)],
              "transformations": [{"id": "organize", "options": {"excludeByName": {"Time": True}, "renameByName": {"Value": "Laptops"}}},
                                  {"id": "sortBy", "options": {"sort": [{"field": xfield, "desc": False}]}}],
              "fieldConfig": {"defaults": {"color": {"mode": "fixed", "fixedColor": color}, "decimals": 0, "min": 0,
                                           "custom": {"fillOpacity": 80, "lineWidth": 0}}, "overrides": []},
              "options": {"xField": xfield, "orientation": "vertical", "showValue": "always", "barWidth": 0.8, "groupWidth": 0.7,
                          "legend": {"showLegend": False, "displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "single"},
                          "xTickLabelRotation": -45 if xfield == 'quarter' else 0, "text": {"valueSize": 12}}})


YESNO = [{"type": "value", "options": {"yes": {"text": "✓", "color": "green", "index": 0}, "no": {"text": "✗", "color": "red", "index": 1}}}]
SRC = [("ad", "AD"), ("pdq", "PDQ"), ("xensam", "Xensam"), ("ems", "FortiClient"), ("trend", "Trend"), ("heimdal", "Heimdal"), ("intune", "Intune"), ("freshservice", "Register")]


def device_table(title, sel, x, y, w, h, desc, cols=None, sort="Hostname"):
    """sel: label matchers inside {}. Three metrics with identical labels, merged into one row per laptop."""
    sels = sel if isinstance(sel, list) else [sel]
    q = lambda metric: '(' + ' or '.join(f'{metric}{{{x}}}' for x in sels) + ')'
    order = cols or ["hostname", "user", "display_name", "assigned", "department", "location", "manufacturer", "model", "status", "Value #A",
                     "Value #B", "Value #C"] + [s for s, _ in SRC] + ["missing", "issues", "serial", "asset_tag", "register_state", "purchased",
                                                                      "age_source", "warranty_end", "os", "class", "class_reason", "location_source"]
    rename = {"hostname": "Hostname", "user": "Last logged on", "display_name": "Name", "assigned": "Assigned to", "department": "Department",
              "location": "Location", "manufacturer": "Make", "model": "Model", "status": "Status", "Value #A": "Last seen", "Value #B": "Age (yrs)",
              "Value #C": "Replace due", "missing": "Missing from", "issues": "Issues", "serial": "Serial / service tag", "asset_tag": "Asset tag",
              "register_state": "Register state", "purchased": "Shipped / bought", "age_source": "Age from", "warranty_end": "Warranty end", "os": "OS",
              "class": "Type", "class_reason": "Type from", "location_source": "Location from", "disagree": "What differs between tools", "agent_trend": "Trend XDR", "agent_pdq": "PDQ agent", "agent_ems": "FortiClient", "agent_heimdal": "Heimdal agent",
              "agents_gap": "Agent gap", "sources": "Seen by", "priority": "Priority", "actions": "Actions", "os_release": "Windows", "edition": "Edition",
              "os_support": "Support", "os_eos": "Support ends", "patch": "Patch level", "os_state": "Problem", **{s: n for s, n in SRC}}
    keep = set(order)
    P.append({"id": pid(), "type": "table", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": [tgt(f'{q("laptop_device_last_seen_timestamp")} * 1000', 'A', table=True),
                          tgt(f'{q("laptop_device_age_years")}', 'B', table=True),
                          tgt(f'{q("laptop_device_replace_due_timestamp")} * 1000', 'C', table=True)],
              "transformations": [{"id": "merge", "options": {}},
                                  {"id": "organize", "options": {"excludeByName": {k: True for k in ["Time", "id", "source_count", "job", "instance"] + ([] if "sources" in order else ["sources"])},
                                                                 "indexByName": {k: i for i, k in enumerate(order)}, "renameByName": rename}},
                                  {"id": "filterFieldsByName", "options": {"include": {"names": [rename.get(k, k) for k in order if k in keep]}}}],
              "fieldConfig": {"defaults": {"custom": {"align": "left", "filterable": True, "cellOptions": {"type": "auto"}, "inspect": True}, "noValue": ""},
                              "overrides": [
                  {"matcher": {"id": "byName", "options": "Last seen"}, "properties": [{"id": "unit", "value": "dateTimeFromNow"}, {"id": "custom.width", "value": 110}]},
                  {"matcher": {"id": "byName", "options": "Replace due"}, "properties": [{"id": "unit", "value": "time:YYYY-MM"}, {"id": "custom.width", "value": 95}]},
                  {"matcher": {"id": "byName", "options": "Age (yrs)"}, "properties": [
                      {"id": "decimals", "value": 1}, {"id": "custom.width", "value": 80},
                      {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                      {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": "green", "value": None}, {"color": "orange", "value": 4}, {"color": "red", "value": 5}]}}]},
                  {"matcher": {"id": "byName", "options": "Status"}, "properties": [
                      {"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}}, {"id": "custom.width", "value": 85},
                      {"id": "mappings", "value": [{"type": "value", "options": {"Active": {"color": "green", "index": 0}, "Stale": {"color": "orange", "index": 1},
                                                                                  "Dormant": {"color": "red", "index": 2}, "Not seen": {"color": "purple", "index": 3}}}]}]},
                  {"matcher": {"id": "byRegexp", "options": "^(AD|PDQ|Xensam|FortiClient|Trend|Heimdal|Intune|Register)$"}, "properties": [
                      {"id": "mappings", "value": YESNO}, {"id": "custom.cellOptions", "value": {"type": "color-text"}}, {"id": "custom.width", "value": 70},
                      {"id": "custom.align", "value": "center"}]},
                  {"matcher": {"id": "byName", "options": "Issues"}, "properties": [{"id": "custom.width", "value": 380}]},
                  {"matcher": {"id": "byName", "options": "Actions"}, "properties": [{"id": "custom.width", "value": 480}]},
                  {"matcher": {"id": "byName", "options": "Support"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-text"}},
                      {"id": "mappings", "value": [{"type": "value", "options": {"Supported": {"color": "green", "index": 0}, "OUT OF SUPPORT": {"color": "red", "index": 1}}}]}]},
                  {"matcher": {"id": "byName", "options": "Problem"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
                      {"id": "custom.width", "value": 250},
                      {"id": "mappings", "value": [{"type": "value", "options": {"Windows 10": {"color": "dark-red", "index": 0}, "Feature update out of support": {"color": "red", "index": 1},
                          "Cumulative updates 2+ months behind": {"color": "orange", "index": 2}, "This month's update outstanding": {"color": "yellow", "index": 3},
                          "Reboot pending 7d+": {"color": "light-orange", "index": 4}, "Support ends within 90 days": {"color": "blue", "index": 5}}}]}]},
                  {"matcher": {"id": "byName", "options": "Priority"}, "properties": [
                      {"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}}, {"id": "custom.width", "value": 70}, {"id": "custom.align", "value": "center"},
                      {"id": "mappings", "value": [{"type": "value", "options": {"P1": {"color": "red", "index": 0}, "P2": {"color": "orange", "index": 1},
                                                                                  "P3": {"color": "yellow", "index": 2}, "P4": {"color": "blue", "index": 3}}}]}]},
                  {"matcher": {"id": "byName", "options": "Windows"}, "properties": [{"id": "custom.width", "value": 150}, {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                      {"id": "mappings", "value": [{"type": "regex", "options": {"pattern": "Windows 10.*|.*(21H2|22H2|23H2)$", "result": {"color": "red", "index": 0}}}]}]},
                  {"matcher": {"id": "byRegexp", "options": "^(Trend XDR|PDQ agent|FortiClient|Heimdal agent)$"}, "properties": [
                      {"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}}, {"id": "custom.width", "value": 95}, {"id": "custom.align", "value": "center"},
                      {"id": "mappings", "value": [{"type": "value", "options": {"ok": {"text": "OK", "color": "green", "index": 0}, "silent": {"text": "Silent", "color": "orange", "index": 1},
                                                                                  "missing": {"text": "MISSING", "color": "red", "index": 2}, "unknown": {"text": "?", "color": "text", "index": 3}}}]}]},
                  {"matcher": {"id": "byName", "options": "What differs between tools"}, "properties": [{"id": "custom.width", "value": 520},
                      {"id": "custom.cellOptions", "value": {"type": "color-text"}}, {"id": "color", "value": {"mode": "fixed", "fixedColor": "orange"}}]},
                  {"matcher": {"id": "byName", "options": "Hostname"}, "properties": [{"id": "custom.width", "value": 130}]}]},
              "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": True, "reducer": ["count"], "fields": ["Hostname"], "countRows": True},
                          "sortBy": [{"displayName": sort, "desc": sort in ("Age (yrs)", "Last seen")}]}})


BASE = 'class=~"${class:regex}",status=~"${status:regex}",location=~"${location:regex}",issues=~`(?i).*${issue:regex}.*`'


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
text("### CABI laptop estate - one list from every tool\n"
     "Every laptop known to **AD, PDQ Connect, Xensam, FortiClient EMS, Trend Vision One, Heimdal, Intune** and the **Freshservice asset register**, joined on hostname "
     "*and* serial number (so a renamed laptop still lines up). **Active** = any tool saw it in the last 30 days, **Stale** 30-90, **Dormant** 90+. "
     "Who = last logged-on user from the agents (assigned user from the register/Intune alongside). Where = register location, else the user's AD office. "
     "Age = ship / warranty start date from PDQ Connect, else register purchase date, else estimated from the model. "
     "Full list: open the table menu > Inspect > Data > **Download CSV**.", 0, y, 24, 3)
y += 3
stat("Laptops in use", 'sum(laptop_devices{class="laptop",status="Active"})', 0, y, desc="Laptops any tool has seen in the last 30 days - the real estate size.")
stat("Stale 30-90d", 'sum(laptop_devices{class="laptop",status="Stale"})', 3, y, steps=gt('green', 0, 'orange', 1), desc="Not seen for 30-90 days: off, in a drawer, or the user is away.")
stat("Dormant 90d+", 'sum(laptop_devices{class="laptop",status="Dormant"})', 6, y, steps=gt('green', 0, 'orange', 1, 'red', 25), desc="Not seen by anything for 90+ days - find, retire or write off.")
stat("Register only", 'max(laptop_issue_devices{issue="In register only - never seen"}) or vector(0)', 9, y, steps=gt('green', 0, 'orange', 1, 'red', 20),
     desc="In the Freshservice asset register but no tool has ever seen it - in stock, lost, or a record to clean up.")
stat("Not in register", 'max(laptop_issue_devices{issue="Not in asset register"}) or vector(0)', 12, y, steps=gt('green', 0, 'orange', 1, 'red', 20),
     desc="Active laptops the tools can see that have no Freshservice asset record.")
stat("Missing an agent", 'max(laptop_required_any_missing)', 15, y, novalue='No data', steps=gt('green', 0, 'orange', 1, 'red', 10),
     desc="Laptops in use that are missing Trend XDR, PDQ or FortiClient (not in that console at all). See the Required agents section.")
stat("Older than policy", 'max(laptop_active_replace_overdue) or vector(0)', 18, y, steps=gt('green', 0, 'orange', 1, 'red', 50),
     desc="Active laptops older than the replacement age (REPLACE_YEARS, default 5) - overdue for replacement.")
stat("Due in 12 months", 'count(((laptop_device_replace_due_timestamp{class="laptop",status="Active"} - time()) > 0) < 31557600) or vector(0)', 21, y,
     steps=gt('blue', 0), desc="Active laptops reaching replacement age in the next 12 months - next year's purchase list.")
y += 4

row("Required agents - every laptop needs Trend XDR, PDQ, FortiClient and Heimdal", y); y += 1
stat("All 4 agents OK", 'max(laptop_required_all_ok)', 0, y, w=4, steps=gt('green', 0), novalue='No data',
     desc="Laptops in use where Trend, PDQ, FortiClient and Heimdal have all checked in within 30 days.")
stat("Compliance", '100 * max(laptop_required_all_ok) / scalar(sum(laptop_devices{class="laptop",status="Active"}))', 4, y, w=4, unit='percent', novalue='No data',
     steps=gt('red', 0, 'orange', 90, 'green', 98), desc="% of laptops in use with all four agents healthy.")
for i, (ag, nm) in enumerate((("Trend", "Missing Trend XDR"), ("PDQ", "Missing PDQ"), ("FortiClient", "Missing FortiClient"), ("Heimdal", "Missing Heimdal"))):
    stat(nm, f'max(laptop_required_agent{{agent="{ag}",state="missing"}})', 8 + 3 * i, y, w=3, steps=gt('green', 0, 'orange', 1, 'red', 10), novalue='No data',
         desc=f"Laptops in use (seen by another tool in the last 30 days) that are not in the {ag} console at all.")
stat("Installed but silent", 'max(laptop_required_any_silent)', 20, y, w=4, novalue='No data', steps=gt('green', 0, 'orange', 1, 'red', 10),
     desc="Laptops in use where one of the agents is in its console but has not checked in for 30+ days while other tools see the laptop - broken or disabled agent.")
y += 4


def pie(title, expr, legend, x, w, desc, overrides, h=9, place="right"):
    P.append({"id": pid(), "type": "piechart", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": [tgt(expr, legend=legend)],
              "fieldConfig": {"defaults": {"decimals": 0, "color": {"mode": "palette-classic"}}, "overrides": overrides},
              "options": {"pieType": "donut", "displayLabels": ["value"], "tooltip": {"mode": "single"},
                          "legend": {"showLegend": True, "displayMode": "table" if place == "right" else "list", "placement": place, "values": ["value", "percent"] if place == "right" else ["value"]},
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})


col = lambda name, c: {"matcher": {"id": "byName", "options": name}, "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]}
rx = lambda pat, c: {"matcher": {"id": "byRegexp", "options": pat}, "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]}
pie("Agent variance - which agents each laptop is missing", 'laptop_agent_combo', '{{combo}}', 0, 6,
    "Every laptop in use, split by what it is missing. Green = Trend XDR, PDQ, FortiClient and Heimdal all present and checking in. Each other slice is a gap combination, "
    "e.g. 'No Trend' = has PDQ and FortiClient but is not in the Trend console.",
    [col("All agents OK", "green"), rx("^No Trend$", "red"), rx("^No PDQ$", "purple"), rx("^No FortiClient$", "orange"), rx("^No Heimdal$", "blue"), rx(".*silent$", "yellow"),
     rx("^No .*/.*", "dark-red"), col("Unknown (consoles not read)", "text")])
for i, ag in enumerate(("Trend", "PDQ", "FortiClient", "Heimdal")):
    pie(f"{'Trend XDR' if ag == 'Trend' else ag}", f'laptop_required_agent{{agent="{ag}",state!="unknown"}}', '{{state}}', 6 + 3 * i, 3,
        f"{ag} on laptops in use. ok = checking in, silent = in the console but quiet 30d+, missing = not in the {ag} console.",
        [col("ok", "green"), col("silent", "orange"), col("missing", "red")], place="bottom")
P.append({"id": pid(), "type": "table", "title": "In one console, missing from another", "datasource": DS, "gridPos": {"x": 18, "y": y, "w": 6, "h": 9},
          "description": "Laptops that are in one console but missing from another. E.g. 'PDQ -> Trend 12' = 12 laptops have PDQ but no Trend XDR agent.",
          "targets": [tgt('laptop_agent_variance', table=True)],
          "transformations": [{"id": "organize", "options": {"excludeByName": {"Time": True, "job": True, "instance": True},
                                                             "indexByName": {"has": 0, "lacks": 1, "Value": 2},
                                                             "renameByName": {"has": "In", "lacks": "Missing from", "Value": "Laptops"}}},
                              {"id": "sortBy", "options": {"sort": [{"field": "Laptops", "desc": True}]}}],
          "fieldConfig": {"defaults": {"custom": {"align": "left"}, "decimals": 0}, "overrides": [
              {"matcher": {"id": "byName", "options": "Laptops"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
                  {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": "green", "value": None}, {"color": "orange", "value": 1}, {"color": "red", "value": 10}]}}]}]},
          "options": {"showHeader": True, "cellHeight": "sm"}})
y += 9
device_table("Laptops missing an agent (or with a silent one)", 'class="laptop",status="Active",location=~"${location:regex}",agents_gap!=""', 0, y, 24, 10,
             "Every laptop in use that is missing Trend XDR, PDQ or FortiClient, or where one has gone quiet. Use the funnel on the Trend / PDQ / FortiClient columns to list e.g. only laptops missing Trend.",
             cols=["hostname", "user", "display_name", "location", "model", "Value #A", "agent_trend", "agent_pdq", "agent_ems", "agent_heimdal", "agents_gap", "sources", "serial"], sort="Hostname")
y += 10

row("Where the tools disagree", y); y += 1
TRUTH = 'scalar(sum(laptop_devices{class="laptop",status="Active"}))'
# 1. each tool's count next to the real number - the real number in its own colour
P.append({"id": pid(), "type": "bargauge", "title": "Laptops each tool sees vs the real number (in use, last 30 days)", "datasource": DS,
          "gridPos": {"x": 0, "y": y, "w": 9, "h": 10},
          "description": "Top bar = laptops in use found by joining every tool. Each tool's bar = how many of those it actually sees. The shorter the bar, the bigger that tool's gap.",
          "targets": [tgt(f'label_replace(sum(laptop_devices{{class="laptop",status="Active"}}), "source", "IN USE (all tools)", "", "")', 'A', '{{source}}'),
                      tgt('sort_desc(laptop_source_laptops_active)', 'B', '{{source}}')],
          "fieldConfig": {"defaults": {"unit": "none", "decimals": 0, "min": 0, "color": {"mode": "fixed", "fixedColor": "blue"},
                                       "thresholds": {"mode": "absolute", "steps": [{"color": "blue", "value": None}]}},
                          "overrides": [{"matcher": {"id": "byName", "options": "IN USE (all tools)"},
                                         "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": "green"}}]}]},
          "options": {"orientation": "horizontal", "displayMode": "basic", "showUnfilled": True, "valueMode": "color", "namePlacement": "left",
                      "sizing": "manual", "minVizHeight": 18, "maxVizHeight": 26, "text": {"titleSize": 13, "valueSize": 15},
                      "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})
# 2. coverage % with traffic-light colours
P.append({"id": pid(), "type": "bargauge", "title": "Coverage - % of in-use laptops each tool knows about", "datasource": DS,
          "gridPos": {"x": 9, "y": y, "w": 8, "h": 10},
          "description": "Green 95%+, orange 80-95%, red under 80%. AD = joined to the domain, Register = has a Freshservice asset record.",
          "targets": [tgt(f'sort_desc(100 * laptop_source_laptops_active / {TRUTH})', 'A', '{{source}}')],
          "fieldConfig": {"defaults": {"unit": "percent", "decimals": 0, "min": 0, "max": 100, "color": {"mode": "thresholds"},
                                       "thresholds": {"mode": "absolute", "steps": [{"color": "red", "value": None}, {"color": "orange", "value": 80}, {"color": "green", "value": 95}]}},
                          "overrides": []},
          "options": {"orientation": "horizontal", "displayMode": "lcd", "showUnfilled": True, "valueMode": "color", "namePlacement": "left",
                      "sizing": "manual", "minVizHeight": 18, "maxVizHeight": 26, "text": {"titleSize": 13, "valueSize": 15},
                      "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})
bars("What they disagree on (laptops)", 'laptop_disagree_devices{type!="(none)"}', '{{type}}', 17, y, 7, 10,
     desc="Name = hostname differs between tools. User = tools report different users in the last 30 days. Agent not checking in = one agent silent 30d+ while others see the laptop this week (broken agent). "
          "Serial = same name, different serials. Duplicate = two records in one tool.", color='orange')
y += 10
P.append({"id": pid(), "type": "table", "title": "The numbers side by side", "datasource": DS, "gridPos": {"x": 0, "y": y, "w": 15, "h": 9},
          "description": "Records = everything the tool holds (servers, desktops, duplicates, old devices included) - this is why the raw totals never match. "
                         "Sees = laptops in use this tool has seen in 30 days. Short by = how many in-use laptops it is missing. "
                         "Only here = laptops no other tool knows. Duplicates = laptops with 2+ records in this tool. "
                         "Counted in gaps = no when the tool failed this run or covers under 25% of laptops (e.g. Intune) - its gaps are then not flagged on each laptop.",
          "targets": [tgt('laptop_source_records', 'A', table=True), tgt('laptop_source_laptops', 'B', table=True),
                      tgt('laptop_source_laptops_active', 'C', table=True), tgt(f'laptop_source_laptops_active * 0 + {TRUTH}', 'D', table=True),
                      tgt(f'{TRUTH} - laptop_source_laptops_active', 'E', table=True), tgt(f'100 * laptop_source_laptops_active / {TRUTH}', 'F', table=True),
                      tgt('laptop_source_only', 'G', table=True), tgt('laptop_source_duplicates', 'H', table=True), tgt('laptop_source_counted', 'I', table=True)],
          "transformations": [{"id": "merge", "options": {}},
                              {"id": "organize", "options": {"excludeByName": {"Time": True, "job": True, "instance": True},
                                                             "indexByName": {"source": 0, "Value #A": 1, "Value #B": 2, "Value #C": 3, "Value #D": 4, "Value #E": 5, "Value #F": 6, "Value #G": 7, "Value #H": 8, "Value #I": 9},
                                                             "renameByName": {"source": "Tool", "Value #A": "Records held", "Value #B": "Laptops (any age)", "Value #C": "Sees (in use)",
                                                                              "Value #D": "Real number", "Value #E": "Short by", "Value #F": "Coverage", "Value #G": "Only here",
                                                                              "Value #H": "Duplicates", "Value #I": "Counted in gaps"}}},
                              {"id": "sortBy", "options": {"sort": [{"field": "Short by", "desc": True}]}}],
          "fieldConfig": {"defaults": {"custom": {"align": "center"}, "decimals": 0}, "overrides": [
              {"matcher": {"id": "byName", "options": "Short by"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
                  {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": "green", "value": None}, {"color": "orange", "value": 5}, {"color": "red", "value": 25}]}}]},
              {"matcher": {"id": "byName", "options": "Coverage"}, "properties": [{"id": "unit", "value": "percent"},
                  {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                  {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": "red", "value": None}, {"color": "orange", "value": 80}, {"color": "green", "value": 95}]}}]},
              {"matcher": {"id": "byName", "options": "Duplicates"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-text"}},
                  {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": "text", "value": None}, {"color": "orange", "value": 1}]}}]},
              {"matcher": {"id": "byName", "options": "Real number"}, "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": "green"}},
                  {"id": "custom.cellOptions", "value": {"type": "color-text"}}]},
              {"matcher": {"id": "byName", "options": "Counted in gaps"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-text"}},
                  {"id": "mappings", "value": [{"type": "value", "options": {"1": {"text": "yes", "color": "green"}, "0": {"text": "no - failed or not rolled out", "color": "text"}}}]}]},
              {"matcher": {"id": "byName", "options": "Tool"}, "properties": [{"id": "custom.align", "value": "left"}]}]},
          "options": {"showHeader": True, "cellHeight": "sm"}})
bars("In-use laptops by how many tools see them", 'laptop_active_by_source_count', '{{sources}} of 8 tools', 15, y, 9, 9,
     desc="8 = in every tool. The low numbers are the laptops behind the mismatched counts - filter the table below to find them.", color='purple')
y += 9
device_table("Laptops where the tools disagree", 'class=~"${class:regex}",status=~"${status:regex}",location=~"${location:regex}",disagree!=""', 0, y, 24, 10,
             "Each row says exactly what differs: the name in each tool, the user each tool reports, which agent has gone quiet, or which tools are missing it.",
             cols=["hostname", "user", "location", "status", "Value #A", "disagree"] + [s_ for s_, _ in SRC] + ["serial", "model"], sort="Hostname")
y += 10

row("Who and where", y); y += 1
bars("Active laptops by location", 'laptop_active_by_location', '{{location}}', 0, y, 8, 10, desc="Register location, else the user's AD office, else IP subnet / AD OU.")
bars("Active laptops by department", 'laptop_active_by_department', '{{department}}', 8, y, 8, 10, desc="From the user's AD department.", color='green')
bars("Active laptops by model", 'laptop_active_by_model', '{{model}}', 16, y, 8, 10, color='orange')
y += 10

row("Age and replacement", y); y += 1
barchart("Replacement forecast - laptops reaching replacement age, by quarter", 'laptop_active_replace_due_by_quarter', 'quarter', 0, y, 12, 9,
         desc="Active laptops reaching REPLACE_YEARS (default 5) in each quarter. Already overdue laptops are in the 'Older than policy' tile.", color='orange')
barchart("Active laptops by age", 'laptop_active_by_age_band', 'band', 12, y, 7, 9, desc="Age from ship/purchase date.", color='blue')
bars("How the age was worked out", 'laptop_active_by_age_source', '{{age_source}}', 19, y, 5, 9,
     desc="PDQ ship date / warranty start = exact. Estimated from model = launch year of the model (approximate). Aim to get everything onto PDQ dates.",
     color='purple')
y += 9

row("Laptop register", y); y += 1
bars("Issues (active + stale laptops)", 'laptop_issue_devices{issue!="(none)"}', '{{issue}}', 0, y, 6, 14,
     desc="Pick an issue in the 'Issue' drop-down at the top to list the laptops.", color='red')
device_table("All laptops - filter with the drop-downs at the top, or the funnel on any column",
             [f'{BASE},{f}=~`(?i).*${{search}}.*`' for f in ("hostname", "serial", "asset_tag")], 6, y, 18, 14,
             "One row per physical laptop. ✓/✗ = known to that tool. Search box matches hostname, serial or asset tag. Inspect > Data > Download CSV for Excel.")
y += 14
device_table("By user (search box matches name or username)", [f'{BASE},{f}=~`(?i).*${{search}}.*`' for f in ("display_name", "user", "assigned")], 0, y, 12, 8,
             "Same list, searched on the user's name.", cols=["display_name", "user", "hostname", "location", "model", "status", "Value #A", "Value #B", "issues"], sort="Name")
device_table("Lost? Register says in use, nothing has seen it for 90 days", 'class="laptop",issues=~".*(not seen 90d|never seen).*"', 12, y, 12, 8,
             "Chase these with the assigned user.", cols=["hostname", "assigned", "location", "register_state", "asset_tag", "serial", "Value #A", "issues"], sort="Last seen")
y += 8

row("Data feeds", y); y += 1
P.append({"id": pid(), "type": "table", "title": "Feed status", "datasource": DS, "gridPos": {"x": 0, "y": y, "w": 8, "h": 7},
          "description": "0 = that source failed on the last run (its laptops then show as 'missing'). kubectl -n monitoring logs job/<latest laptop-collector job>",
          "targets": [tgt('laptop_section_ok', table=True)],
          "transformations": [{"id": "organize", "options": {"excludeByName": {"Time": True, "job": True, "instance": True}, "renameByName": {"section": "Source", "Value": "Status"}}}],
          "fieldConfig": {"defaults": {"custom": {"align": "left"}}, "overrides": [{"matcher": {"id": "byName", "options": "Status"}, "properties": [
              {"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
              {"id": "mappings", "value": [{"type": "value", "options": {"1": {"text": "OK", "color": "green"}, "0": {"text": "Failed", "color": "red"}}}]}]}]},
          "options": {"showHeader": True, "cellHeight": "sm"}})
stat("Last run", 'time() - max(laptop_collector_last_run_timestamp)', 8, y, w=4, h=7, unit='dtdurations', novalue='never',
     steps=gt('green', 0, 'orange', 7200, 'red', 21600), desc="Collector runs hourly.")
stat("Unclassified devices", 'sum(laptop_devices{class="unknown"}) or vector(0)', 12, y, w=4, h=7, steps=gt('green', 0, 'orange', 1),
     desc="Devices with no chassis/model/OU/name evidence. Set Type to 'unknown' at the top to review them, then tune LAPTOP_OU_REGEX / LAPTOP_NAME_REGEX in laptops.env.")
text("**Tuning** (laptops.env in Secret laptop-collector-creds): `REPLACE_YEARS` (default 5), `ACTIVE_DAYS` (30), `DORMANT_DAYS` (90), "
     "`LAPTOP_OU_REGEX`, `LAPTOP_NAME_REGEX`, `SITE_SUBNETS` (\"10.10.0.0/16=Wallingford; ...\"), `FS_LAPTOP_TYPES`.\n\n"
     "**Age**: comes from PDQ Connect warranty data (API, custom fields or `PDQ_WARRANTY_CSV`). Dell/Lenovo warranty APIs (`dell.env`, `lenovo.env`) optional for gaps.", 16, y, 8, 7)
y += 7


row("Helpdesk - get every laptop aligned", y); y += 1
text("""### The standard every laptop must meet
| | Requirement | Why |
|---|---|---|
| 1 | **Supported Windows 11 feature update** - Enterprise: 24H2, 25H2 or 26H2. Pro: 25H2 or 26H2 | Windows 10, 22H2, Enterprise 23H2 (ended 10 Nov 2026) and Pro 24H2 (ended 13 Oct 2026) get no security updates |
| 1b | **Latest monthly cumulative update within 14 days** | Cyber Essentials v3.3: high/critical updates within 14 days - missing it is an automatic fail |
| 2 | **Trend Vision One (XDR) agent** checking in | Endpoint detection and response |
| 3 | **FortiClient** (EMS-managed, current version, AV on, signatures current) | AV, web filter, VPN / ZTNA |
| 4 | **PDQ Connect agent** checking in | Software deployment |
| 4b | **Heimdal agent** checking in | Windows / third-party patching |
| 5 | **Freshservice asset record** with the right user and state | Asset register / audit |
| 6 | **Domain joined** (in AD) | Group Policy, sign-in, management |
| 7 | **Standard name** `<site>-<service tag>-L`, one record per tool | So every tool lines up |

**Priorities:** **P1** security gap - fix this week · **P2** agent / management gap · **P3** record keeping · **P4** tidy-up.
Work the list below top to bottom; it updates every hour, so fixed laptops drop off on their own.""", 0, y, 10, 13)
text("""### How to fix each action
- **Install Trend XDR agent / Install FortiClient** - PDQ Connect > Packages > deploy the Trend Vision One agent or FortiClient (EMS) installer to the laptop (or a PDQ group of all laptops missing it). No PDQ agent? Install it first, or send the user the installer / EMS invitation.
- **Install Heimdal agent** - Heimdal Dashboard > Guide > agent installer (MSI with the customer key), deploy with PDQ; it appears in Active Clients within minutes and picks up its group policy.
- **Install PDQ Connect agent** - deploy the PDQ Connect agent MSI via GPO / Intune, or install manually with the org key; it appears in PDQ within minutes.
- **Repair agent (not checking in)** - check the laptop is online; restart the agent service; if still silent, reinstall via PDQ. Check the user is not off-network for 30+ days.
- **Feature update out of support** - 24H2/25H2: deploy the 26H2 *enablement package* with PDQ (small, one reboot). 23H2/22H2/Windows 10: full upgrade to 26H2 via PDQ feature update or the installation assistant (check the model supports Windows 11; if not, put it on the replacement list).
- **Cumulative updates 2+ months behind** - P1, over the 14-day limit: PDQ Connect > Windows updates > deploy the latest cumulative update, reboot, check it drops off. Repeat offenders: check Windows Update / PDQ errors on the laptop.
- **This month's update outstanding** - due within 14 days of Patch Tuesday: make sure the PDQ patch deployment reached it; chase laptops that are rarely online.
- **Reboot pending 7d+** - updates are installed but not active until restart: ask the user to restart (or schedule a reboot in PDQ).
- **Update FortiClient / AV signatures / AV back on** - FortiClient EMS > Endpoints > select > Update / Sync; confirm the endpoint profile has AV enabled.
- **Recover laptop - user has left** - log a Freshservice ticket, collect the laptop, wipe and re-issue or retire.
- **Add to Freshservice asset register / Fix register state** - create or edit the asset: service tag, user, location, state *In Use*.
- **Join to the domain** - join `cabi.org` and move into OU *CABI Laptops*, or rebuild.
- **Not seen 90d+** - contact the assigned user. Found: switch on / connect to update. Gone: disable the AD object, remove it from EMS, Trend and PDQ (frees licences) and set the Freshservice state to Disposed / Lost.
- **Register only** - check the stock cupboard / user; set state to In Stock or Disposed.
- **Rename / duplicate record** - rename to `<site>-<service tag>-L` and reboot; delete the old duplicate in the console that shows it.""", 10, y, 14, 13)
y += 13

y = heimdal_section(y, "Workstation", "laptops")

row("Windows compliance - feature update and monthly patches (Cyber Essentials: supported OS, updates within 14 days)", y); y += 1
osq = lambda st: f'max(laptop_os_compliance{{state="{st}"}})'
stat("OS compliant", '100 * max(laptop_os_compliance{state="Compliant"}) / scalar(sum(laptop_devices{class="laptop",status="Active"}))', 0, y, w=4, unit='percent',
     novalue='No data', steps=gt('red', 0, 'orange', 85, 'green', 98), desc="% of laptops in use on a supported feature update, patched within the last month, no reboot outstanding.")
for i, (st, nm, c1) in enumerate((("Windows 10", "Windows 10", "red"), ("Feature update out of support", "Feature update out of support", "red"),
                                   ("Cumulative updates 2+ months behind", "Patches 2+ months behind", "red"),
                                   ("This month's update outstanding", "This month's patch outstanding", "orange"),
                                   ("Reboot pending 7d+", "Reboot pending 7d+", "orange"))):
    stat(nm, osq(st), 4 + 4 * i, y, w=4, novalue='0', steps=gt('green', 0, c1, 1),
         desc={"Windows 10": "Windows 10 is out of support - upgrade or replace.",
               "Feature update out of support": "Windows 11 22H2 / 23H2 (all editions) or 24H2 Pro - no security updates.",
               "Cumulative updates 2+ months behind": "Missed at least two monthly updates - over the Cyber Essentials 14-day limit (automatic fail).",
               "This month's update outstanding": "Has last month's update but not this month's - fine for up to 14 days after Patch Tuesday.",
               "Reboot pending 7d+": "Updates installed but the laptop has not restarted for 7+ days."}[st])
y += 4
pie("Laptops by Windows compliance", 'laptop_os_compliance', '{{state}}', 0, 8,
    "Each laptop in use counted once, by its most serious OS problem.",
    [col("Compliant", "green"), col("Windows 10", "dark-red"), col("Feature update out of support", "red"), col("Cumulative updates 2+ months behind", "orange"),
     col("This month's update outstanding", "yellow"), col("Reboot pending 7d+", "light-orange"), col("Support ends within 90 days", "blue"),
     col("Unknown OS version - check", "text")], h=10)
P.append({"id": pid(), "type": "bargauge", "title": "Windows version and edition - supported?", "datasource": DS, "gridPos": {"x": 8, "y": y, "w": 8, "h": 10},
          "description": "Red = out of support for that edition (no security updates). Enterprise gets 36 months per feature update, Pro 24 months.",
          "targets": [tgt('sort_desc(laptop_os_release_support)', legend='{{release}} {{edition}} - {{supported}}')],
          "fieldConfig": {"defaults": {"decimals": 0, "min": 0, "color": {"mode": "fixed", "fixedColor": "text"}},
                          "overrides": [rx(".* - yes$", "green"), rx(".* - no$", "red"), rx(".* - unknown$", "text")]},
          "options": {"orientation": "horizontal", "displayMode": "basic", "showUnfilled": True, "valueMode": "color", "namePlacement": "left",
                      "sizing": "manual", "minVizHeight": 16, "maxVizHeight": 22, "text": {"titleSize": 12, "valueSize": 13},
                      "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})
P.append({"id": pid(), "type": "bargauge", "title": "Monthly patch level (by servicing branch)", "datasource": DS, "gridPos": {"x": 16, "y": y, "w": 8, "h": 10},
          "description": "'This month' = has the newest cumulative update seen in the estate. 'Last month' = one update behind (OK for 14 days after release). "
                         "'2+ months behind' = over the 14-day limit. 24H2, 25H2 and 26H2 share the same monthly update.",
          "targets": [tgt('laptop_cu_count', legend='{{release}} - {{level}}')],
          "fieldConfig": {"defaults": {"decimals": 0, "min": 0, "color": {"mode": "fixed", "fixedColor": "text"}},
                          "overrides": [rx(".* - this month$", "green"), rx(".* - last month$", "yellow"), rx(".* - 2\\+ months behind$", "red")]},
          "options": {"orientation": "horizontal", "displayMode": "basic", "showUnfilled": True, "valueMode": "color", "namePlacement": "left",
                      "sizing": "manual", "minVizHeight": 16, "maxVizHeight": 22, "text": {"titleSize": 12, "valueSize": 13},
                      "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})
y += 10
device_table("Laptops not compliant on Windows", 'class="laptop",status="Active",location=~"${location:regex}",os_state!~"Compliant|"', 0, y, 24, 10,
             "Every laptop in use with an OS problem. Patch level = build.revision (higher revision = newer monthly update). Filter the Problem column to work one issue at a time.",
             cols=["os_state", "hostname", "display_name", "user", "location", "os_release", "edition", "os_support", "os_eos", "patch", "Value #A", "model"], sort="Problem")
y += 10
stat("Laptops fully aligned", 'max(laptop_helpdesk_aligned)', 0, y, w=4, steps=gt('green', 0), novalue='No data',
     desc="Laptops in use with no P1-P3 actions (P4 tidy-ups allowed).")
stat("Aligned %", '100 * max(laptop_helpdesk_aligned) / scalar(sum(laptop_devices{class="laptop",status="Active"}))', 4, y, w=4, unit='percent', novalue='No data',
     steps=gt('red', 0, 'orange', 80, 'green', 95), desc="Target 95%+.")
for i, (pr, col_) in enumerate((("P1", "red"), ("P2", "orange"), ("P3", "yellow"), ("P4", "blue"))):
    stat(f"{pr} laptops", f'max(laptop_helpdesk_laptops_by_priority{{priority="{pr}"}})', 8 + 4 * i, y, w=4, novalue='0',
         steps=[{"color": col_, "value": None}], desc=f"Laptops whose most urgent action is {pr}.")
y += 4
bars("Actions to do (laptops)", 'laptop_helpdesk_action', '{{priority}}  {{action}}', 0, y, 12, 11,
     desc="Each action and how many laptops need it. Use the Priority / Actions column filters in the worklist to work through one action at a time.", color='orange')
pie("Windows version on laptops in use", 'laptop_active_by_os_release', '{{release}}', 12, 12,
    "Anything older than Windows 11 24H2 needs updating (P1).",
    [rx("Windows 10.*", "red"), rx(".*(21H2|22H2|23H2)$", "orange"), rx(".*(24H2|25H2|build 26[3-9]\\d\\d\\))$", "green"), col("Unknown", "text")], h=11)
y += 11
device_table("Helpdesk worklist - work top to bottom (P1 first)", 'class="laptop",location=~"${location:regex}",priority!=""', 0, y, 24, 14,
             "One row per laptop that needs something doing. Filter the Priority or Actions column (funnel icon) to work one action at a time. "
             "Inspect > Data > Download CSV to hand a site's list to a local engineer.",
             cols=["priority", "hostname", "display_name", "user", "location", "model", "os_release", "Value #A", "actions", "agent_trend", "agent_pdq", "agent_ems", "agent_heimdal", "status", "serial", "asset_tag"],
             sort="Priority")
y += 14

var = lambda name, label, query, default_all=True, multi=True: {
    "name": name, "label": label, "type": "query", "datasource": DS, "query": {"query": query, "refId": "v"}, "definition": query,
    "refresh": 2, "includeAll": True, "multi": multi, "allValue": ".*", "sort": 1,
    "current": {"selected": True, "text": ["All"], "value": ["$__all"]} if default_all else {}}
dash = {
    "uid": "cabi-laptops", "title": "Laptop Estate", "tags": ["cabi", "laptops", "assets"], "timezone": "browser", "schemaVersion": 39, "version": 1,
    "editable": True, "refresh": "30m", "time": {"from": "now-24h", "to": "now"}, "graphTooltip": 0,
    "links": [{"title": "FortiClient", "url": "/d/cabi-forticlient", "type": "link"}, {"title": "Heimdal Patching", "url": "/d/cabi-heimdal", "type": "link"}, {"title": "Trend Vision One", "url": "/d/cabi-tv1", "type": "link"},
              {"title": "Microsoft Security", "url": "/d/cabi-ms-security", "type": "link"}],
    "templating": {"list": [
        {"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus", "current": {}, "hide": 2},
        {"name": "class", "label": "Type", "type": "custom", "query": "laptop,unknown,desktop", "multi": True, "includeAll": True, "allValue": ".*",
         "current": {"selected": True, "text": ["laptop"], "value": ["laptop"]},
         "options": [{"text": t, "value": t, "selected": t == "laptop"} for t in ("laptop", "unknown", "desktop")]},
        var("status", "Status", "label_values(laptop_device_last_seen_timestamp, status)"),
        var("location", "Location", 'label_values(laptop_device_last_seen_timestamp{class=~"${class:regex}"}, location)'),
        var("issue", "Issue", 'label_values(laptop_issue_devices{issue!="(none)"}, issue)', multi=False),
        {"name": "search", "label": "Search", "type": "textbox", "query": "", "current": {"text": "", "value": ""}},
    ]},
    "panels": P}
json.dump(dash, open('laptop-estate-dashboard.json', 'w'), indent=2, ensure_ascii=False)
print(len(P), 'panels written to laptop-estate-dashboard.json')

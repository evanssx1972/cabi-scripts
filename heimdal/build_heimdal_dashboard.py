#!/usr/bin/env python3
"""Builds heimdal-patching-dashboard.json (uid cabi-heimdal) from the metrics pushed by heimdal-metrics.py (job="heimdal").
   python3 build_heimdal_dashboard.py  ->  heimdal-patching-dashboard.json   (import into '4. Servers, network & backups' or Security)"""
import json

DS = {"type": "prometheus", "uid": "${datasource}"}
P, NID = [], [0]
T = 'type=~"${type:regex}"'
TP = 'type=~"${type:regex}",policy=~"${policy:regex}"'


def pid():
    NID[0] += 1
    return NID[0]


def tgt(expr, ref='A', legend='', table=False, instant=True):
    t = {"refId": ref, "datasource": DS, "expr": expr, "instant": instant, "range": not instant, "legendFormat": legend}
    if table: t["format"] = "table"
    return t


def gt(*pairs):  # gt('green', 0, 'orange', 1, 'red', 10): base colour, then (colour, from-value) pairs
    s = [{"color": pairs[0], "value": None}]
    for i in range(2, len(pairs), 2): s.append({"color": pairs[i], "value": pairs[i + 1]})
    return s


def text(md, x, y, w, h): P.append({"id": pid(), "type": "text", "title": "", "gridPos": {"x": x, "y": y, "w": w, "h": h}, "options": {"mode": "markdown", "content": md}})


def row(title, y): P.append({"id": pid(), "type": "row", "title": title, "collapsed": False, "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []})


def stat(title, expr, x, y, w=6, h=4, desc='', steps=None, unit='none', novalue='No data', decimals=0):
    P.append({"id": pid(), "type": "stat", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": [tgt(expr)],
              "fieldConfig": {"defaults": {"unit": unit, "decimals": decimals, "noValue": novalue, "color": {"mode": "thresholds"},
                                           "thresholds": {"mode": "absolute", "steps": steps or gt('blue', 0)}}, "overrides": []},
              "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}, "colorMode": "background", "graphMode": "none",
                          "justifyMode": "center", "textMode": "value", "orientation": "auto", "wideLayout": True, "showPercentChange": False}})


def col(name, c): return {"matcher": {"id": "byName", "options": name}, "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]}
def rx(pat, c): return {"matcher": {"id": "byRegexp", "options": pat}, "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]}


def bars(title, targets, x, y, w, h, desc='', unit='none', color='blue', overrides=None, steps=None, maxv=None, decimals=0):
    d = {"unit": unit, "decimals": decimals, "min": 0, "color": {"mode": "thresholds" if steps else "fixed", "fixedColor": color}}
    if steps: d["thresholds"] = {"mode": "absolute", "steps": steps}
    if maxv is not None: d["max"] = maxv
    P.append({"id": pid(), "type": "bargauge", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": targets, "fieldConfig": {"defaults": d, "overrides": overrides or []},
              "options": {"orientation": "horizontal", "displayMode": "basic", "showUnfilled": True, "valueMode": "color", "namePlacement": "left",
                          "sizing": "manual", "minVizHeight": 16, "maxVizHeight": 24, "text": {"titleSize": 12, "valueSize": 13},
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})


def ts(title, targets, x, y, w, h, desc='', unit='none', overrides=None, maxv=None, steps=None):
    d = {"unit": unit, "min": 0, "custom": {"lineWidth": 2, "fillOpacity": 10, "spanNulls": True, "showPoints": "never"}, "color": {"mode": "palette-classic"}}
    if maxv is not None: d["max"] = maxv
    if steps: d["thresholds"] = {"mode": "absolute", "steps": steps}; d["custom"]["thresholdsStyle"] = {"mode": "dashed"}
    P.append({"id": pid(), "type": "timeseries", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": targets, "fieldConfig": {"defaults": d, "overrides": overrides or []},
              "options": {"legend": {"showLegend": True, "displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "multi"}}})


STATE_MAP = [{"type": "value", "options": {"Fully patched": {"color": "green", "index": 0}, "Only non-critical missing": {"color": "light-green", "index": 1},
                                           "Install failures": {"color": "orange", "index": 2}, "Critical/Important due (< 14 days)": {"color": "yellow", "index": 3},
                                           "Critical/Important missing > 14 days": {"color": "red", "index": 4}, "Not checked in": {"color": "purple", "index": 5}}}]
SEV_MAP = [{"type": "value", "options": {"Critical/Important": {"color": "red", "index": 0}, "Other security": {"color": "yellow", "index": 1}, "Non-security": {"color": "text", "index": 2}}}]
cbg = lambda name, mapping, w=None: {"matcher": {"id": "byName", "options": name}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
                                                                                                  {"id": "mappings", "value": mapping}] + ([{"id": "custom.width", "value": w}] if w else [])}
prop = lambda name, *kv: {"matcher": {"id": "byName", "options": name}, "properties": [{"id": k, "value": v} for k, v in kv]}


def table(title, targets, x, y, w, h, desc, rename, keep, sort=None, overrides=None, merge=True):
    P.append({"id": pid(), "type": "table", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": targets,
              "transformations": ([{"id": "merge", "options": {}}] if merge and len(targets) > 1 else []) + [
                  {"id": "organize", "options": {"excludeByName": {"Time": True, "job": True, "instance": True}, "renameByName": rename,
                                                 "indexByName": {k: i for i, k in enumerate(keep)}}},
                  {"id": "filterFieldsByName", "options": {"include": {"names": [rename.get(k, k) for k in keep]}}}],
              "fieldConfig": {"defaults": {"custom": {"align": "left", "filterable": True, "inspect": True}, "noValue": ""}, "overrides": overrides or []},
              "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": True, "reducer": ["count"], "countRows": True, "fields": ""},
                          **({"sortBy": [{"displayName": sort[0], "desc": sort[1]}]} if sort else {})}})


ACTIVE = f'sum(heimdal_endpoints_active{{{T}}})'
COMPL = f'sum(heimdal_endpoints_compliant{{{T}}})'
y = 0
text("### Heimdal patching - are we getting patches on, and on time?\n"
     "From the Heimdal API (job `heimdal`, hourly). **Compliant** = checked in within 14 days and no **critical/important** Microsoft update missing for more than **14 days** "
     "(the Cyber Essentials limit). **Success rate** = installed / (installed + failed) over the last 90 days. **Critical/Important** = Microsoft severity, or a security update with CVSS 7+ (Heimdal often reports severity 'None'). **Days to patch** = Patch Tuesday of the update's month to install date. "
     "Use **Type** (Server / Workstation) and **Policy** at the top to narrow it down.", 0, y, 24, 3)
y += 3
# row 1 - where we are now
stat("Endpoints checked in (14 days)", ACTIVE, 0, y, desc="Endpoints with the Heimdal agent that checked in within 14 days.")
stat("Patch compliance (14-day rule)", f'100 * {COMPL} / {ACTIVE}', 6, y, unit='percent', steps=gt('red', 0, 'orange', 90, 'green', 98),
     desc="Checked-in endpoints with no critical/important update missing for more than 14 days. Target 98%+.")
stat("Endpoints over 14 days", f'sum(heimdal_endpoints_by_state{{{T},state="Critical/Important missing > 14 days"}}) or vector(0)', 12, y,
     steps=gt('green', 0, 'red', 1), desc="Checked-in endpoints with a critical/important update outstanding for more than 14 days - Cyber Essentials automatic fail.")
stat("Fully patched", f'sum(heimdal_endpoints_fully_patched{{{T}}})', 18, y, steps=gt('green', 0), desc="Checked-in endpoints with no Microsoft update missing at all.")
y += 4
# row 2 - how well the patching runs
stat("Install success rate (90 days)", 'max(heimdal_install_success_ratio)', 0, y, unit='percentunit', decimals=1, steps=gt('red', 0, 'orange', 0.9, 'green', 0.97),
     desc="Installed / (installed + failed) for every Microsoft update in the last 90 days.")
stat("Failed installs (90 days)", 'sum(heimdal_updates{status="failed"}) or vector(0)', 6, y, steps=gt('green', 0, 'orange', 1, 'red', 25),
     desc="Update installs Heimdal reports as failed. Detail in the Failed installs table.")
stat("Median days to patch (crit/imp)", 'max(heimdal_days_to_patch{severity="Critical/Important",stat="median"})', 12, y, decimals=1, unit='d',
     steps=gt('green', 0, 'orange', 7, 'red', 14), desc="Half of critical/important updates are installed within this many days of release.")
stat("Installed within 14 days (crit/imp)", 'max(heimdal_installed_within_ce_ratio{severity="Critical/Important"})', 18, y, unit='percentunit', decimals=0,
     steps=gt('red', 0, 'orange', 0.85, 'green', 0.95), desc="Share of critical/important updates installed within 14 days of release (Cyber Essentials).")
y += 4

row("Trend", y); y += 1
ts("Patch compliance over time", [tgt(f'100 * sum by (type) (heimdal_endpoints_compliant{{{T}}}) / sum by (type) (heimdal_endpoints_active{{{T}}})', legend='{{type}}', instant=False)],
   0, y, 12, 8, "Builds up from the first collector run. Dashed lines = 90% / 98% targets.", unit='percent', maxv=100, steps=gt('red', 0, 'orange', 90, 'green', 98))
ts("Missing updates on checked-in endpoints", [tgt(f'sum by (severity) (heimdal_missing_updates{{{T}}})', legend='{{severity}}', instant=False)],
   12, y, 12, 8, "Count of missing Microsoft updates across all checked-in endpoints. Should drop after each patch cycle.",
   overrides=[col("Critical/Important", "red"), col("Other", "yellow")])
y += 8
P.append({"id": pid(), "type": "barchart", "title": "Updates by release month - installed, failed, still missing", "datasource": DS,
          "gridPos": {"x": 0, "y": y, "w": 12, "h": 9},
          "description": "Every Microsoft update record from the last 90 days, by the month the update was released.",
          "targets": [tgt('sum by (month, status) (heimdal_updates_by_month)', table=True)],
          "transformations": [{"id": "groupingToMatrix", "options": {"columnField": "status", "rowField": "month", "valueField": "Value"}},
                              {"id": "organize", "options": {"renameByName": {"month\\status": "Month", "installed": "Installed", "failed": "Failed", "notinstalled": "Still missing"},
                                                             "indexByName": {"month\\status": 0, "installed": 1, "failed": 2, "notinstalled": 3}}},
                              {"id": "sortBy", "options": {"sort": [{"field": "Month", "desc": False}]}}],
          "fieldConfig": {"defaults": {"decimals": 0, "min": 0, "custom": {"fillOpacity": 85, "lineWidth": 0}, "color": {"mode": "palette-classic"}},
                          "overrides": [col("Installed", "green"), col("Failed", "red"), col("Still missing", "orange")]},
          "options": {"xField": "Month", "orientation": "vertical", "stacking": "normal", "showValue": "auto", "groupWidth": 0.7, "barWidth": 0.9,
                      "legend": {"showLegend": True, "displayMode": "list", "placement": "bottom"}, "tooltip": {"mode": "multi"}}})
P.append({"id": pid(), "type": "piechart", "title": "Endpoints by patch state", "datasource": DS, "gridPos": {"x": 12, "y": y, "w": 6, "h": 9},
          "description": "Each endpoint counted once, by its worst state.",
          "targets": [tgt(f'sum by (state) (heimdal_endpoints_by_state{{{T}}})', legend='{{state}}')],
          "fieldConfig": {"defaults": {"decimals": 0, "color": {"mode": "palette-classic"}},
                          "overrides": [col("Fully patched", "green"), col("Only non-critical missing", "light-green"), col("Install failures", "orange"),
                                        rx("Critical/Important due.*", "yellow"), rx("Critical/Important missing.*", "red"), col("Not checked in", "purple")]},
          "options": {"pieType": "donut", "displayLabels": ["value"], "tooltip": {"mode": "single"},
                      "legend": {"showLegend": True, "displayMode": "list", "placement": "bottom", "values": ["value"]},
                      "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})
bars("Compliance by Heimdal policy", [tgt(f'sort(100 * sum by (policy) (heimdal_policy_compliant{{{TP}}}) / sum by (policy) (heimdal_policy_endpoints{{{TP}}}))', legend='{{policy}}')],
     18, y, 6, 9, "Checked-in endpoints in each Heimdal group policy meeting the 14-day rule. A low policy usually means its patch schedule or reboot settings need changing.",
     unit='percent', steps=gt('red', 0, 'orange', 90, 'green', 98), maxv=100)
y += 9

row("Speed - how quickly patches go on", y); y += 1
bars("Days from release to install", [tgt('heimdal_days_to_patch{stat="median"}', 'A', '{{severity}} - median'), tgt('heimdal_days_to_patch{stat="p90"}', 'B', '{{severity}} - slowest 10%')],
     0, y, 8, 8, "Median and 90th percentile. Critical/important should be well under 14 days.", unit='d', decimals=1, steps=gt('green', 0, 'orange', 7, 'red', 14))
bars("Installed within 14 days of release", [tgt('heimdal_installed_within_ce_ratio', legend='{{severity}}')], 8, y, 8, 8,
     "Share of installed updates that went on within 14 days.", unit='percentunit', steps=gt('red', 0, 'orange', 0.85, 'green', 0.95), maxv=1)
bars("Median days to patch - servers vs workstations", [tgt('heimdal_days_to_patch_by_type', legend='{{type}}')], 16, y, 8, 8,
     "All severities.", unit='d', decimals=1, steps=gt('green', 0, 'orange', 7, 'red', 14))
y += 8

row("What needs doing", y); y += 1
LBL = '+ on (host, type) group_left (policy, state, agent, os) (0 * heimdal_endpoint_last_seen_timestamp{' + TP + ',state!="Fully patched"})'
table("Endpoints not compliant or with problems - worst first",
      [tgt(f'heimdal_endpoint_last_seen_timestamp{{{TP},state!="Fully patched"}} * 1000', 'A', table=True),
       tgt(f'heimdal_endpoint_missing_critical {LBL}', 'B', table=True), tgt(f'heimdal_endpoint_oldest_missing_days {LBL}', 'C', table=True),
       tgt(f'heimdal_endpoint_failed {LBL}', 'D', table=True), tgt(f'heimdal_endpoint_missing_other {LBL}', 'E', table=True)],
      0, y, 24, 11, "Every endpoint that is not fully patched. Filter the State column to work one problem at a time. 'Not checked in' = agent quiet 14+ days (off, broken agent or gone).",
      {"host": "Endpoint", "type": "Type", "policy": "Policy", "state": "State", "os": "OS", "agent": "Agent", "Value #A": "Last check-in",
       "Value #B": "Crit/Imp missing", "Value #C": "Oldest missing (days)", "Value #D": "Failed (90d)", "Value #E": "Other missing"},
      ["state", "host", "type", "policy", "os", "Value #B", "Value #C", "Value #E", "Value #D", "Value #A", "agent"], sort=("Oldest missing (days)", True),
      overrides=[cbg("State", STATE_MAP, 260), prop("Last check-in", ("unit", "dateTimeFromNow"), ("custom.width", 120)),
                 prop("Oldest missing (days)", ("decimals", 0), ("custom.cellOptions", {"type": "color-text"}),
                      ("thresholds", {"mode": "absolute", "steps": gt('green', 0, 'orange', 7, 'red', 15)})),
                 prop("Crit/Imp missing", ("custom.cellOptions", {"type": "color-text"}), ("thresholds", {"mode": "absolute", "steps": gt('green', 0, 'red', 1)})),
                 prop("Failed (90d)", ("custom.cellOptions", {"type": "color-text"}), ("thresholds", {"mode": "absolute", "steps": gt('text', 0, 'orange', 1)}))])
y += 11
table("Most-missing updates", [tgt('heimdal_missing_kb_endpoints', table=True)], 0, y, 12, 10,
      "Updates missing on the most endpoints - one deployment of these clears the most gaps.",
      {"kb": "KB", "title": "Update", "severity": "Severity", "released": "Released", "Value": "Endpoints missing it"},
      ["kb", "title", "severity", "released", "Value"], sort=("Endpoints missing it", True), overrides=[cbg("Severity", SEV_MAP, 140)])
table("Failed installs (newest first)", [tgt(f'heimdal_failed_install_timestamp{{{T}}} * 1000', table=True)], 12, y, 12, 10,
      "Check the endpoint's Windows Update log / disk space / pending reboot, then re-push from Heimdal.",
      {"host": "Endpoint", "type": "Type", "kb": "KB", "title": "Update", "severity": "Severity", "Value": "When"},
      ["Value", "host", "type", "kb", "title", "severity"], sort=("When", True),
      overrides=[prop("When", ("unit", "dateTimeAsLocal"), ("custom.width", 150)), cbg("Severity", SEV_MAP, 140)])
y += 10

row("Data feed", y); y += 1
P.append({"id": pid(), "type": "table", "title": "Heimdal API calls", "datasource": DS, "gridPos": {"x": 0, "y": y, "w": 8, "h": 6},
          "description": "0 = that call failed on the last run (401/403 = API key or trusted IP). kubectl -n monitoring logs job/<latest heimdal-collector job>",
          "targets": [tgt('heimdal_section_ok', table=True)],
          "transformations": [{"id": "organize", "options": {"excludeByName": {"Time": True, "job": True, "instance": True}, "renameByName": {"section": "Call", "Value": "Status"}}}],
          "fieldConfig": {"defaults": {"custom": {"align": "left"}}, "overrides": [cbg("Status", [{"type": "value", "options": {"1": {"text": "OK", "color": "green"}, "0": {"text": "Failed", "color": "red"}}}])]},
          "options": {"showHeader": True, "cellHeight": "sm"}})
stat("Last run", 'time() - max(heimdal_collector_last_run_timestamp)', 8, y, w=4, h=6, unit='dtdurations', novalue='never', steps=gt('green', 0, 'orange', 7200, 'red', 21600))
text("**Tuning** (heimdal.env): `HEIMDAL_DAYS` (90 - history window), `HEIMDAL_CE_DAYS` (14 - compliance limit), `HEIMDAL_ACTIVE_DAYS` (14 - counts as checked in).\n\n"
     "Heimdal allows 10 API calls a minute per endpoint, so the collector pauses between pages; a run takes a few minutes on a big estate.", 12, y, 12, 6)

var = lambda name, label, q: {"name": name, "label": label, "type": "query", "datasource": DS, "query": {"query": q, "refId": "v"}, "definition": q, "refresh": 2,
                              "includeAll": True, "multi": True, "allValue": ".*", "sort": 1, "current": {"selected": True, "text": ["All"], "value": ["$__all"]}}
dash = {"uid": "cabi-heimdal", "title": "Heimdal Patching", "tags": ["cabi", "patching", "heimdal", "security"], "timezone": "browser", "schemaVersion": 39,
        "version": 1, "editable": True, "refresh": "30m", "time": {"from": "now-30d", "to": "now"},
        "links": [{"title": "Server Estate", "url": "/d/cabi-servers111", "type": "link"}, {"title": "Laptop Estate", "url": "/d/cabi-laptops", "type": "link"},
                  {"title": "Cyber Essentials", "url": "/d/cabi-cyber-essentials", "type": "link"}],
        "templating": {"list": [{"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus", "current": {}, "hide": 2},
                                var("type", "Type", "label_values(heimdal_endpoint_last_seen_timestamp, type)"),
                                var("policy", "Policy", 'label_values(heimdal_endpoint_last_seen_timestamp{type=~"${type:regex}"}, policy)')]},
        "panels": P}
json.dump(dash, open('heimdal-patching-dashboard.json', 'w'), indent=2, ensure_ascii=False)
print(len(P), 'panels written to heimdal-patching-dashboard.json')

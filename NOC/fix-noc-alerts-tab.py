#!/usr/bin/env python3
"""NOC hub: take security (SOC) alerts off the NOC alert panels, and replace the unreadable 'What fired when' history.
Run on kubernetes-master-01 from ~/hubs (it reads alert_areas.py there):
  cd ~/hubs; set -a; source ~/.config/cabi/grafana.env; set +a
  python3 fix-noc-alerts-tab.py            DRY RUN: shows what changes, writes nothing to Grafana
  python3 fix-noc-alerts-tab.py --apply    backs up, then writes the new source dashboards (cabi-alerts, cabi-noc) to json files for import

Changes (source dashboards in Archive - the NOC hub copies them on publish):
  cabi-alerts panel 'Firing now (newest first)'  - SOC alerts removed; empty label columns replaced by one 'Where' column
  cabi-alerts panel 'What fired when'            - replaced by 'Alerts by area' (one row per area) + 'What fired in this period' table
  cabi-noc    panel 'Firing now' (Overview tab)  - SOC alerts removed
'SOC alert' = any alert alert_areas.py puts on a SOC hub tab, so this follows that file:
  - Prometheus panels filter on the live cabi:noc_alerts 'tab' label, so new security alerts drop off by themselves.
  - The Overview table reads Alertmanager directly, so it filters on the current list of SOC alert names
    (re-run this script after adding security alerts)."""
import copy, json, os, re, ssl, sys, time, urllib.request
sys.path.insert(0, os.getcwd())
from alert_areas import TABS, classify

APPLY = "--apply" in sys.argv
G = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/")
TOK = os.environ.get("GRAFANA_TOKEN") or sys.exit("GRAFANA_TOKEN not set - source ~/.config/cabi/grafana.env")
CTX = ssl.create_default_context()
def get(path):
    r = urllib.request.Request(G + path, headers={"Authorization": f"Bearer {TOK}"})
    return json.load(urllib.request.urlopen(r, context=CTX, timeout=60))

SOC_TABS = [t[1] for t in TABS if t[0] == "soc"]
SOC_RX = "|".join(SOC_TABS)   # plain names: re.escape would add "\ " which PromQL rejects
NOT_SOC = f'unless on (alertname) group by (alertname) (cabi:noc_alerts{{tab=~"{SOC_RX}"}})'
SEL = 'severity=~"$severity",namespace=~"$namespace"'
TABF = f'tab!~"{SOC_RX}",{SEL}'

# current SOC alert names (for the Alertmanager-based Overview table)
rules = get("/api/datasources/proxy/uid/PBFA97CFB590B2093/api/v1/rules?type=alert")["data"]["groups"]
soc_names = sorted({r["name"] for g in rules for r in g["rules"]
                    if classify({"alertname": r["name"], **(r.get("labels") or {})})[1] in SOC_TABS})
print(f"SOC tabs: {', '.join(SOC_TABS)}")
print(f"{len(soc_names)} alert rules land on SOC tabs and will be hidden from the NOC panels:")
for i in range(0, len(soc_names), 4): print("   " + "  ".join(f"{n:40}" for n in soc_names[i:i+4]))

def panels(d):
    for p in d["panels"]:
        yield p
        for c in p.get("panels", []) or []: yield c
def find(d, title):
    m = [p for p in panels(d) if p.get("title") == title]
    if len(m) != 1: sys.exit(f"Expected one panel '{title}' in {d['uid']}, found {len(m)} - nothing changed")
    return m[0]

# ------------------------------------------------------------------ cabi-alerts
A = get("/api/dashboards/uid/cabi-alerts"); da = A["dashboard"]; orig_a = copy.deepcopy(da)
fire = find(da, "Firing now (newest first)")
print("\n== cabi-alerts / Firing now (newest first)")
for t in fire["targets"]:
    old = t["expr"]
    if "cabi:noc_alerts{tab=~" in old: print(f"   {t['refId']}: already filtered"); continue
    w = f"max without (alertstate) (ALERTS{{alertstate=\"firing\",alertname!~\"Watchdog|InfoInhibitor\",{SEL}}})" if t["refId"] == "A" else f"({old})"
    # Where = the most specific non-empty label (later wins); added to both queries so the merge still lines up
    for lab in ["job", "namespace", "instance", "site", "server", "host", "switch", "pod"]:
        w = f'label_replace({w}, "where", "$1", "{lab}", "(.+)")'
    t["expr"] = f"({w}) {NOT_SOC}"
    print(f"   {t['refId']}: was  {old}\n       now  {t['expr'][:160]}{'...' if len(t['expr']) > 160 else ''}")
tr = fire.get("transformations", [])
if not any(x["id"] == "filterFieldsByName" for x in tr):
    i = next((k + 1 for k, x in enumerate(tr) if x["id"] == "merge"), 0)
    tr.insert(i, {"id": "filterFieldsByName", "options": {"include": {"pattern": "^(alertname|severity|where|Value #A|Value #B)$"}}})
    for x in tr:
        if x["id"] == "organize":
            o = x["options"]; o.setdefault("renameByName", {})["where"] = "Where"
            idx = o.setdefault("indexByName", {})
            if idx: idx["where"] = max(idx.values()) + 1
    fire["transformations"] = tr
    ov = fire["fieldConfig"].setdefault("overrides", [])
    ov.append({"matcher": {"id": "byName", "options": "Where"}, "properties": [{"id": "noValue", "value": "-"}, {"id": "custom.width", "value": 260}]})
    print("   columns: kept Firing since, Severity, Alert, + new 'Where' (most specific of pod/switch/host/server/site/instance/namespace/job); other label columns hidden")
fire["description"] = ("Infrastructure alerts firing now, newest first. Security alerts are on the SOC hub, not here. "
                       "'Where' is the most specific thing named on the alert (pod, switch, host, server, site, instance, namespace or job).")

hist = find(da, "What fired when")
y0, h0 = hist["gridPos"]["y"], hist["gridPos"]["h"]
ds = hist.get("datasource") or {"type": "prometheus", "uid": "${datasource}"}
SEV = [{"type": "value", "options": {"0": {"text": "info", "color": "#5a5f6a", "index": 0},
                                     "1": {"text": "warning", "color": "orange", "index": 1},
                                     "2": {"text": "critical", "color": "red", "index": 2}}}]
timeline = {"id": hist["id"], "type": "state-timeline", "title": "Alerts by area", "datasource": ds,
  "description": "One row per area. Amber = a warning was firing in that area, red = a critical. A gap = nothing firing. "
                 "Hover for the time; the table below says which alerts. Security alerts are on the SOC hub.",
  "gridPos": {"x": 0, "y": y0, "w": 24, "h": 9},
  "targets": [{"refId": "A", "datasource": ds, "expr": f"max by (tab) (cabi:noc_alerts:severity{{{TABF}}})",
               "legendFormat": "{{tab}}", "interval": "5m"}],
  "fieldConfig": {"defaults": {"mappings": SEV, "color": {"mode": "thresholds"},
       "thresholds": {"mode": "absolute", "steps": [{"color": "#5a5f6a", "value": None}, {"color": "orange", "value": 1}, {"color": "red", "value": 2}]},
       "custom": {"fillOpacity": 85, "lineWidth": 0}}, "overrides": []},
  "options": {"showValue": "never", "mergeValues": True, "rowHeight": 0.8, "alignValue": "left",
              "legend": {"showLegend": False}, "tooltip": {"mode": "single", "sort": "none"}}}
base = f"cabi:noc_alerts{{{TABF}}}"
per = f"max by (alertname, tab) ({base})"
def q(ref, e): return {"refId": ref, "datasource": ds, "expr": e, "instant": True, "range": False, "format": "table"}
table = {"id": max(p["id"] for p in panels(da)) + 1, "type": "table", "title": "What fired in this period", "datasource": ds,
  "description": "Every infrastructure alert that fired in the selected time range. Hours firing = how long any instance of it was firing; "
                 "long-running ones at the top are the ones to fix or tune. Change the time picker to look further back.",
  "gridPos": {"x": 0, "y": y0 + 9, "w": 24, "h": 10},
  "targets": [q("A", f"max by (alertname, tab) (max_over_time(cabi:noc_alerts:severity{{{TABF}}}[$__range]))"),
              q("B", f"count_over_time(({per})[$__range:5m]) * 5 / 60"),
              q("C", f"max_over_time((timestamp({per}))[$__range:5m]) * 1000"),
              q("D", f"max_over_time((count by (alertname, tab) ({base}))[$__range:5m])")],
  "transformations": [{"id": "merge", "options": {}},
     {"id": "organize", "options": {"excludeByName": {"Time": True},
        "indexByName": {"alertname": 0, "tab": 1, "Value #A": 2, "Value #B": 3, "Value #D": 4, "Value #C": 5},
        "renameByName": {"alertname": "Alert", "tab": "Area", "Value #A": "Worst", "Value #B": "Hours firing",
                         "Value #C": "Last firing", "Value #D": "Most at once"}}}],
  "fieldConfig": {"defaults": {"custom": {"align": "auto"}}, "overrides": [
     {"matcher": {"id": "byName", "options": "Worst"}, "properties": [{"id": "mappings", "value": SEV},
        {"id": "custom.cellOptions", "value": {"type": "color-background"}}, {"id": "custom.width", "value": 110}]},
     {"matcher": {"id": "byName", "options": "Hours firing"}, "properties": [{"id": "decimals", "value": 1}, {"id": "unit", "value": "none"},
        {"id": "custom.cellOptions", "value": {"type": "gauge", "mode": "basic"}}, {"id": "min", "value": 0}]},
     {"matcher": {"id": "byName", "options": "Last firing"}, "properties": [{"id": "unit", "value": "dateTimeFromNow"}, {"id": "custom.width", "value": 150}]},
     {"matcher": {"id": "byName", "options": "Most at once"}, "properties": [{"id": "decimals", "value": 0}, {"id": "custom.width", "value": 120}]},
     {"matcher": {"id": "byName", "options": "Area"}, "properties": [{"id": "custom.width", "value": 200}]}]},
  "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": False}, "sortBy": [{"displayName": "Hours firing", "desc": True}]}}
shift = (y0 + 19) - (y0 + h0)
for p in da["panels"]:
    if p is not hist and p["gridPos"]["y"] >= y0 + h0: p["gridPos"]["y"] += shift
da["panels"] = [x for p in da["panels"] for x in ([timeline, table] if p is hist else [p])]
print("\n== cabi-alerts / What fired when -> 'Alerts by area' (timeline, one row per area) + 'What fired in this period' (table)")
print(f"   panels below moved down {shift} rows")

# ------------------------------------------------------------------ cabi-noc (Overview tab, Alertmanager table)
N = get("/api/dashboards/uid/cabi-noc"); dn = N["dashboard"]; orig_n = copy.deepcopy(dn)
fn = find(dn, "Firing now")
cols = [c for t in fn["targets"] for c in (t.get("columns") or [])]
al = [c for c in cols if str(c.get("selector", "")).endswith("alertname")]   # 'area' is also built from alertname (value mappings) - prefer the plain one
col = next((c.get("text") for c in al if c.get("text") == "alertname"), None) or next((c.get("text") or c.get("selector") for c in al), None)
print("\n== cabi-noc / Firing now (Overview tab)")
if not col:
    print("   SKIPPED: could not find the alertname column in the Alertmanager query. Columns: " + json.dumps(cols)[:400])
else:
    rx = "^(" + "|".join(re.escape(n) for n in soc_names) + ")$"
    tr = [x for x in fn.get("transformations", []) if x.get("options", {}).get("_cabi") != "hide-soc"]
    tr.insert(0, {"id": "filterByValue", "options": {"_cabi": "hide-soc", "type": "exclude", "match": "any",
                  "filters": [{"fieldName": col, "config": {"id": "regex", "options": {"value": rx}}}]}})
    fn["transformations"] = tr
    print(f"   hides rows where '{col}' is one of the {len(soc_names)} SOC alerts")

if not APPLY:
    print("\nDRY RUN - nothing written. Run again with --apply."); sys.exit(0)
ts = time.strftime("%Y%m%d-%H%M")
os.makedirs(os.path.expanduser("~/noc-review"), exist_ok=True)
for uid, o, d in [("cabi-alerts", orig_a, da), ("cabi-noc", orig_n, dn)]:
    b = os.path.expanduser(f"~/noc-review/{uid}-before-{ts}.json"); json.dump(o, open(b, "w"), indent=2)
    out = os.path.expanduser(f"~/noc-review/{uid}-new.json"); json.dump(d, open(out, "w"), indent=2, ensure_ascii=False)
    print(f"backup {b}\nnew    {out}")
print(f"""
Next:
  ~/scripts/import-dashboard.sh ~/noc-review/cabi-alerts-new.json "Archive"
  ~/scripts/import-dashboard.sh ~/noc-review/cabi-noc-new.json "Archive"
Rollback:
  ~/scripts/import-dashboard.sh ~/noc-review/cabi-alerts-before-{ts}.json "Archive"
  ~/scripts/import-dashboard.sh ~/noc-review/cabi-noc-before-{ts}.json "Archive"
  (then snapshot and publish the noc hub again)""")

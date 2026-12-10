#!/usr/bin/env python3
"""Tile doctor - why is a hub tile empty? Read-only. Run in ~/hubs after publish_hubs.py (dry run is enough).
  set -a; source ~/.config/cabi/grafana.env; set +a
  python3 tile_doctor.py [hub ...]        default: every hub
For each tile (stat / gauge) whose query returns nothing it says which metric it needs and whether Prometheus has it:
  METRIC MISSING  - nothing collects it (collector stopped, never deployed, or renamed)  -> fix the collector
  NO MATCH        - the metric exists but the filter / picker value matches nothing       -> fix the query or picker
  QUERY ERROR     - Prometheus rejected the query                                         -> fix the query
Tiles that show "0" by design when there is nothing to count are skipped."""
import json, os, re, ssl, sys, urllib.parse, urllib.request, urllib.error
HERE = os.path.dirname(os.path.abspath(__file__)); sys.path.insert(0, HERE)
import cabi_dash as K
G = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/"); TOK = os.environ.get("GRAFANA_TOKEN") or sys.exit("GRAFANA_TOKEN not set")
def prom(q):
    url = f"{G}/api/datasources/proxy/uid/{K.PROM['uid']}/api/v1/query?" + urllib.parse.urlencode({"query": q})
    try:
        r = json.load(urllib.request.urlopen(urllib.request.Request(url, headers={"Authorization": f"Bearer {TOK}"}), context=ssl.create_default_context(), timeout=60))
        return r.get("data", {}).get("result", []), None
    except urllib.error.HTTPError as e:
        try: return None, json.loads(e.read()).get("error", str(e))
        except Exception: return None, str(e)
MACROS = [(r"\$\{__range_s\}|\$__range_s", "86400"), (r"\$\{__range_ms\}|\$__range_ms", "86400000"), (r"\$\{__range\}|\$__range", "1d"),
          (r"\$\{__rate_interval\}|\$__rate_interval", "5m"), (r"\$\{__interval_ms\}|\$__interval_ms", "300000"), (r"\$\{__interval\}|\$__interval", "5m")]
FUNCS = set("""abs absent absent_over_time avg avg_over_time bottomk ceil changes clamp clamp_max clamp_min count count_over_time count_values day_of_month
day_of_week days_in_month delta deriv exp floor group histogram_quantile holt_winters hour idelta increase irate label_join label_replace last_over_time ln log10 log2
max max_over_time min min_over_time minute month predict_linear present_over_time quantile quantile_over_time rate resets round scalar sgn sort sort_desc sqrt stddev
stddev_over_time stdvar sum sum_over_time time timestamp topk vector year by without on ignoring group_left group_right bool and or unless offset""".split())
names = [a for a in sys.argv[1:] if not a.startswith("-")] or sorted(f[:-5] for f in os.listdir(os.path.join(HERE, "build")) if f.endswith(".json") and "-v2" not in f)
totals = {"ok": 0, "missing": 0, "nomatch": 0, "error": 0}
for n in names:
    b = json.load(open(os.path.join(HERE, "build", f"{n}.json")))
    vals = {}
    for v in b.get("templating", {}).get("list", []):
        c = (v.get("current") or {}).get("value"); c = c[0] if isinstance(c, list) and c else c
        vals[v.get("name")] = ".*" if c in (None, "", "$__all", "All") else str(c)
    print(f"== {b['title'].replace(' (publishing - do not use)', '')}")
    for p in b["panels"]:
        if p.get("type") not in K.TILE_TYPES: continue
        if str(((p.get("fieldConfig") or {}).get("defaults") or {}).get("noValue", "")) == "0": continue
        if ((p.get("datasource") or {}).get("type") or "prometheus") != "prometheus": continue
        for t in p.get("targets", []):
            e = t.get("expr")
            if not e or ((t.get("datasource") or {}).get("type") or "prometheus") != "prometheus": continue
            q = e
            for pat, rep in MACROS: q = re.sub(pat, rep, q)
            q = re.sub(r"\$\{([A-Za-z_]\w*)(?::\w+)?\}|\$([A-Za-z_]\w*)", lambda m: vals.get(m.group(1) or m.group(2), ".*"), q)
            name = t.get("legendFormat") or p.get("title") or "?"
            res, err = prom(q)
            if err: totals["error"] += 1; print(f"  QUERY ERROR   {name}: {err[:120]}\n                {e[:140]}"); continue
            if res: totals["ok"] += 1; continue
            metrics = sorted({m for m in re.findall(r"(?<![\w:\"'.])([a-zA-Z_:][\w:]*)\s*(?=\{|\[|\)|$|\s)", re.sub(r'"[^"]*"', '""', q))
                              if m not in FUNCS and not re.fullmatch(r"\d+[smhdwy]?", m)})
            missing = []
            for m in metrics:
                r, _ = prom(f'count by (job) ({{__name__="{m}"}})')
                if not r: missing.append(m)
            if missing: totals["missing"] += 1; print(f"  METRIC MISSING {name}: {', '.join(missing)}")
            else: totals["nomatch"] += 1; print(f"  NO MATCH      {name}: metrics exist ({', '.join(metrics)}) but this query returns nothing\n                {e[:140]}")
print(f"\n{totals['ok']} tiles with data, {totals['missing']} missing a metric, {totals['nomatch']} matching nothing, {totals['error']} query errors")

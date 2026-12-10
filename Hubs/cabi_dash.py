"""cabi_dash - the shared kit for CABI Grafana hubs (Grafana 13, tabbed dashboards).

A hub = one dashboard with tabs. Each tab holds sections; each section shows
  its tiles (stat/gauge/polystat) on one auto-grid row, up to 8 across, then
  its tables / charts full width, one under another (maps get a tall row of their own).
Panels come from two places:
  - native panels made with tile(), table(), chart(), bars(), text() below (the long-term way), and
  - snapshots of existing dashboards (sources/<uid>.json) while they are being converted.
Every panel, wherever it comes from, is restyled to the CABI standard (see restyle()).
publish_hubs.py turns a Hub into Grafana's tabbed format and saves it."""
import copy, json, os, re

HERE = os.path.dirname(os.path.abspath(__file__))
PROM = {"type": "prometheus", "uid": "PBFA97CFB590B2093"}
TILE_TYPES = {"stat", "gauge", "grafana-polystat-panel"}
MAP_TYPES = {"canvas", "andrewbmchugh-flow-panel", "nodeGraph", "geomap"}
COLS, TABLE_H, MAP_H = 8, 320, 720

# ---------------------------------------------------------------- standards
GREEN, AMBER, RED, BLUE, GREY = "green", "orange", "red", "blue", "text"
def steps(*pairs):                       # steps(None,'green', 1,'orange', 10,'red')
    return [{"color": c, "value": v} for v, c in zip(pairs[0::2], pairs[1::2])]
LO = lambda a, r: steps(None, GREEN, a, AMBER, r, RED)      # higher is worse
HI = lambda a, r: steps(None, RED, r, AMBER, a, GREEN)      # lower is worse
INFO = steps(None, BLUE)
NOT_CONNECTED = [{"type": "value", "options": {"-1": {"text": "Not connected", "color": GREY, "index": 0}}}]
def var_key(v):
    """What makes two picker variables 'the same': type, query and data source."""
    ds = v.get("datasource"); ds = ds.get("uid") if isinstance(ds, dict) else ds
    return json.dumps([v.get("type"), v.get("query"), ds], sort_keys=True)
def var_suffix(uid): return re.sub(r"[^a-z0-9]+", "_", uid.lower().removeprefix("cabi-")).strip("_")
def rename_vars(obj, renames):
    """Point $old / ${old} / ${old:fmt} / [[old]] at the new variable names, anywhere in a panel or variable."""
    s = json.dumps(obj)
    for old, new in renames.items():
        s = re.sub(r"\$\{" + re.escape(old) + r"(?=[}:])", "${" + new, s)
        s = re.sub(r"\$" + re.escape(old) + r"(?![A-Za-z0-9_])", "$" + new, s)
        s = re.sub(r"\[\[" + re.escape(old) + r"(?=[\]:])", "[[" + new, s)
    return json.loads(s)
def merge_vars(sources):
    """sources: {uid: Source} in first-use order -> (variables for the hub, {uid: {old name: new name}}).
    A later dashboard using an existing name for something different gets its own copy (e.g. $dc -> $dc_vmware)."""
    tmpl, renames = {}, {}
    for uid, s in sources.items():
        own = {v.get("name"): f"{v.get('name')}_{var_suffix(uid)}" for v in s.templating
               if v.get("name") in tmpl and var_key(tmpl[v.get("name")]) != var_key(v)}
        for v in s.templating:
            n = v.get("name"); v = rename_vars(copy.deepcopy(v), own)
            if n in own: v["name"] = own[n]; v["label"] = f"{v.get('label') or n} ({s.title})"; tmpl[own[n]] = v
            else: tmpl.setdefault(n, v)
        if own: renames[uid] = own
    return tmpl, renames
slug = lambda t: re.sub(r"-+", "-", re.sub(r"[^a-z0-9]+", "-", t.lower())).strip("-")

def restyle(p):
    """Apply the CABI look to any panel (native or imported)."""
    t, o = p.get("type"), p.setdefault("options", {})
    if t == "stat":
        tg = p.get("targets") or []
        if p.get("title") and len(tg) == 1 and not tg[0].get("legendFormat"):
            tg[0]["legendFormat"] = p["title"]; p["title"] = ""
        o.update({"textMode": "value_and_name", "justifyMode": "center", "wideLayout": False,
                  "text": {"titleSize": 13, "valueSize": 26}, "colorMode": o.get("colorMode", "background"), "graphMode": "none"})
    elif t == "bargauge":
        o.update({"text": {"titleSize": 13, "valueSize": 16}, "sizing": "manual", "minVizHeight": 20, "maxVizHeight": 28,
                  "namePlacement": "left", "showUnfilled": True})
    elif t == "table":
        o["cellHeight"] = "sm"
        p.setdefault("fieldConfig", {}).setdefault("defaults", {}).setdefault("custom", {})["filterable"] = True
    elif t == "timeseries":
        o.setdefault("legend", {}).update({"displayMode": "table", "placement": "right"})
    return p

# ---------------------------------------------------------------- native panels
def _t(expr, ref="A", legend=None, table=False, instant=True):
    d = {"refId": ref, "datasource": PROM, "expr": expr, "instant": instant, "range": not instant}
    if legend: d["legendFormat"] = legend
    if table: d["format"] = "table"
    return d
def tile(name, expr, thresholds=LO(1, 10), desc="", link=None, unit="short", decimals=0, novalue="0", mappings=None):
    return {"type": "stat", "title": "", "description": desc, "datasource": PROM, "targets": [_t(expr, legend=name)],
            "fieldConfig": {"defaults": {"unit": unit, "decimals": decimals, "noValue": novalue, "mappings": mappings or [],
                            "color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": thresholds},
                            **({"links": [{"title": "Open", "url": link, "oneClick": True}]} if link else {})}, "overrides": []},
            "options": {"colorMode": "background", "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}}
def table(title, exprs, columns, desc="", sort=None, overrides=(), novalue="Nothing to show"):
    """columns = [(field, header), ...] in display order; exprs merged when more than one."""
    keep = [c for c, _ in columns]
    return {"type": "table", "title": title, "description": desc, "datasource": PROM,
            "targets": [_t(e, chr(65 + i), table=True) for i, e in enumerate(exprs)],
            "transformations": ([{"id": "merge", "options": {}}] if len(exprs) > 1 else []) + [
                {"id": "filterFieldsByName", "options": {"include": {"names": keep}}},
                {"id": "organize", "options": {"renameByName": dict(columns), "indexByName": {k: i for i, k in enumerate(keep)}}}],
            "options": {"showHeader": True, "sortBy": sort or [], "footer": {"show": False}},
            "fieldConfig": {"defaults": {"custom": {"align": "left"}, "noValue": novalue}, "overrides": list(overrides)}}
def chart(title, series, desc="", unit="short", lo=0, hi=None):
    """series = [(expr, legend), ...] - a line chart over time."""
    return {"type": "timeseries", "title": title, "description": desc, "datasource": PROM,
            "targets": [_t(e, chr(65 + i), legend=l, instant=False) for i, (e, l) in enumerate(series)],
            "fieldConfig": {"defaults": {"unit": unit, **({"min": lo} if lo is not None else {}), **({"max": hi} if hi is not None else {}), "custom": {"fillOpacity": 10, "lineWidth": 2, "showPoints": "never"}}, "overrides": []},
            "options": {"tooltip": {"mode": "multi", "sort": "desc"}}}
def bars(title, expr, legend, desc="", unit="short"):
    return {"type": "bargauge", "title": title, "description": desc, "datasource": PROM, "targets": [_t(expr, legend=legend)],
            "fieldConfig": {"defaults": {"unit": unit, "min": 0, "color": {"mode": "fixed", "fixedColor": "blue"}}, "overrides": []},
            "options": {"orientation": "horizontal", "displayMode": "basic", "valueMode": "color",
                        "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}}
def gauge(name, expr, thresholds=None, desc="", link=None, unit="percent", lo=0, hi=100, decimals=0, novalue="-"):
    """A ring gauge (core Grafana panel) - good for scores and percentages on exec pages."""
    th = thresholds or steps(None, RED, 60, AMBER, 85, GREEN)
    return {"type": "gauge", "title": "", "description": desc, "datasource": PROM, "targets": [_t(expr, legend=name)],
            "fieldConfig": {"defaults": {"unit": unit, "min": lo, "max": hi, "decimals": decimals, "noValue": novalue,
                            "color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": th},
                            **({"links": [{"title": "Open", "url": link, "oneClick": True}]} if link else {})}, "overrides": []},
            "options": {"showThresholdMarkers": True, "showThresholdLabels": False, "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}}
def geomap(title, expr, desc="", centre=(20, 15), zoom=2):
    """Sites on a world map, coloured by status (-1 grey, 0 red, 0.5 amber, 1 green). The query must return one series per site
    with labels site, lat, lon (see worldmap.py)."""
    return {"type": "geomap", "title": title, "description": desc, "datasource": PROM,
            "targets": [_t(expr, table=True)],
            "transformations": [{"id": "convertFieldType", "options": {"conversions": [
                {"targetField": "lat", "destinationType": "number"}, {"targetField": "lon", "destinationType": "number"}]}}],
            "fieldConfig": {"defaults": {"color": {"mode": "thresholds"}, "thresholds": {"mode": "absolute", "steps": steps(None, "#808080", 0, RED, 0.5, AMBER, 1, GREEN)},
                            "mappings": [{"type": "value", "options": {"1": {"text": "OK"}, "0.5": {"text": "Degraded"}, "0": {"text": "Down"},
                                                                       "-1": {"text": "Not monitored yet"}}}]}, "overrides": []},
            "options": {"view": {"id": "coords", "lat": centre[0], "lon": centre[1], "zoom": zoom, "allLayers": True},
                        "controls": {"showZoom": True, "mouseWheelZoom": True, "showAttribution": True},
                        "basemap": {"type": "carto", "name": "Basemap", "config": {"theme": "auto", "showLabels": True}},
                        "layers": [{"type": "markers", "name": "Sites", "tooltip": True, "location": {"mode": "coords", "latitude": "lat", "longitude": "lon"},
                                    "config": {"showLegend": False, "style": {"size": {"fixed": 14}, "color": {"field": "Value"}, "opacity": 0.9,
                                               "symbol": {"mode": "fixed", "fixed": "img/icons/marker/circle.svg"},
                                               "text": {"mode": "field", "field": "site"},
                                               "textConfig": {"fontSize": 12, "offsetY": -16, "textAlign": "center", "textBaseline": "bottom"}}}}],
                        "tooltip": {"mode": "details"}}}
def text(markdown, title=""):
    return {"type": "text", "title": title, "options": {"mode": "markdown", "content": markdown}}

# ---------------------------------------------------------------- "what changed" markers on every chart of a hub
def ann_tags(name, tags, colour="blue"):
    """Grafana's own annotations with these tags (e.g. releases posted by ado-releases.sh / the pipeline step: tag "release")."""
    return {"name": name, "enable": True, "iconColor": colour, "datasource": {"type": "grafana", "uid": "-- Grafana --"},
            "target": {"type": "tags", "tags": list(tags), "matchAny": True, "limit": 300}}
def ann_prom(name, expr, title, text="", colour="orange", value_is_time=False, step="5m"):
    """A marker wherever the query returns something. value_is_time: the value is the event time in ms (e.g. a *_timestamp * 1000)."""
    return {"name": name, "enable": True, "iconColor": colour, "datasource": PROM, "expr": expr, "step": step,
            "titleFormat": title, "textFormat": text, "useValueForTime": value_is_time}
ANN = {   # the standard set; hubs pick from these
    "releases": ann_tags("Releases", ["release"], "blue"),
    "firewall": ann_prom("Firewall changes", "max by (device, user, action, path) (secextra_fortigate_config_change) * 1000",
                         "FortiGate change by {{user}}", "{{device}}: {{action}} {{path}}", "orange", value_is_time=True),
    "deploys": ann_prom("Kubernetes deploys", "changes(kube_deployment_status_observed_generation[5m]) > 0",
                        "Deploy {{namespace}}/{{deployment}}", "", "purple"),
    "reboots": ann_prom("Reboots", "(changes(node_boot_time_seconds[10m]) > 0) or (changes(windows_system_boot_time_timestamp_seconds[10m]) > 0)",
                        "Reboot {{instance}}", "", "yellow", step="10m"),
    "critical": ann_prom("Critical alerts", 'ALERTS{alertstate="firing",severity="critical"}', "{{alertname}}", "{{instance}}{{namespace}}", "red", step="2m"),
    "meraki": ann_prom("Meraki changes", "max by (admin, network, page, label) (meraki_config_change_timestamp) * 1000",
                       "Meraki change by {{admin}}", "{{network}}: {{page}} - {{label}}", "green", value_is_time=True),
    "security": ann_prom("Critical security alerts", 'ALERTS{alertstate="firing",severity="critical",team="security"}', "{{alertname}}", "{{user}}{{instance}}", "red", step="2m"),
}

# ---------------------------------------------------------------- snapshots of existing dashboards
class Source:
    def __init__(self, uid):
        f = os.path.join(HERE, "sources", f"{uid}.json")
        if not os.path.exists(f): raise SystemExit(f"Missing sources/{uid}.json - run: python3 publish_hubs.py --snapshot")
        d = json.load(open(f)); self.uid = uid; self.d = d.get("dashboard", d)
        self.title = self.d.get("title", uid); self.templating = (self.d.get("templating") or {}).get("list", [])
    @staticmethod
    def _heading(p):
        """A short markdown text panel that is only a heading ("### Estate health ...") starts a new section."""
        c = (p.get("options") or {}).get("content", "")
        if p.get("type") == "text" and c.lstrip().startswith("#") and (p.get("gridPos") or {}).get("h", 9) <= 3:
            return re.sub(r"[*_`]", "", c.strip().split("\n")[0].lstrip("#")).strip()
    def sections(self, drop=None, split_on_headings=False):
        """[(row title, [panels], folded)] in reading order; panels inside collapsed rows included."""
        out, cur = [], ["", [], False]
        for p in sorted(self.d.get("panels", []), key=lambda p: (p.get("gridPos", {}).get("y", 0), p.get("gridPos", {}).get("x", 0))):
            if p.get("type") == "row":
                if cur[1]: out.append(tuple(cur))
                if p.get("collapsed"):                        # a folded row keeps its own panels; what follows it is a new section
                    out.append((p.get("title", ""), [copy.deepcopy(x) for x in p.get("panels", [])], True)); cur = ["", [], False]
                else: cur = [p.get("title", ""), [], False]
                continue
            if drop and p.get("type") == "text" and drop in json.dumps(p.get("options", {})): continue
            hd = self._heading(p) if split_on_headings else None
            if hd is not None:
                if cur[1]: out.append(tuple(cur))
                cur = [hd, [], False]; continue
            cur[1].append(copy.deepcopy(p))
        if cur[1]: out.append(tuple(cur))
        out = [s for s in out if s[1]]
        for _, ps, _ in out:
            for p in ps: p["_src"] = (self.uid, p.get("id"))
        return out

# ---------------------------------------------------------------- hub structure
HELP = re.compile(r"^how to read", re.I)
def tidy(t, limit=45):
    """Keep short section titles as they are ("Veeam - jobs"); cut long ones at the first dash, then drop a trailing (...)."""
    t = (t or "").strip()
    if len(t) > limit and " - " in t: t = t.split(" - ")[0].strip()
    if len(t) > limit: t = re.sub(r"\s*\([^)]*\)\s*$", "", t).strip()
    return t
class Section:
    def __init__(self, title, panels, folded=False, help=False):
        self.title, self.panels, self.folded, self.help = title, panels, folded, help
class Tab:
    def __init__(self, title, sources=()):
        self.title, self.sections, self.subtabs, self.sources = title, [], [], list(sources)
    def section(self, title, *panels):
        self.sections.append(Section(title, list(panels))); return self
class Hub:
    def __init__(self, uid, title, folder, time="now-24h", refresh="1m", tags=(), description=""):
        self.uid, self.title, self.folder, self.time, self.refresh = uid, title, folder, time, refresh
        self.tags, self.description, self.tabs, self.sources = sorted(set(tags) | {"cabi", "hub"}), description, [], {}
        self.annotations = []
    def annotate(self, *keys):
        """Show "what changed" markers on this hub's charts: keys from ANN (releases, firewall, meraki, deploys, reboots, critical, security)."""
        self.annotations += [ANN[k] for k in keys]; return self
    def tab(self, title):
        t = Tab(title); self.tabs.append(t); return t
    def _src(self, uid):
        if uid not in self.sources: self.sources[uid] = Source(uid)
        return self.sources[uid]
    def tab_from(self, title, *uids, names=None):
        """A tab made of whole existing dashboards; with several, each section is prefixed with its dashboard's short name."""
        t = Tab(title, uids); multi = len(uids) > 1; helps = []
        for u in uids:
            s = self._src(u); short = (names or {}).get(u, s.title)
            for rt, ps, folded in s.sections(split_on_headings=True):
                if HELP.match(rt or ""):                      # "How to read this dashboard" rows: folded, at the end of the tab
                    helps.append(Section(f"How to read: {short}" if multi else "How to read this tab", ps, True, True)); continue
                rt = tidy(rt)
                name = (f"{short} - {rt}" if rt else short) if multi else (rt or short)
                t.sections.append(Section(name, ps, folded))
        t.sections += helps
        self.tabs.append(t); return t
    def subtabs_from(self, title, uid, rename=None, drop=None):
        """A tab whose sub-tabs are the rows of one dashboard (e.g. the SOC sections)."""
        t = Tab(title, [uid]); s = self._src(uid)
        for rt, ps, _ in s.sections(drop=drop):
            sub = Tab((rename or (lambda x: x))(rt) or title); sub.sections.append(Section("", ps)); t.subtabs.append(sub)
        self.tabs.append(t); return t

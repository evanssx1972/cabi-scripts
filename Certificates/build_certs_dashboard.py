#!/usr/bin/env python3
"""Builds the website certificates source dashboard (uid cabi-certificates), shown as the "Certificates" tab of the NOC hub.
   python3 build_certs_dashboard.py      -> certificates-dashboard.json (import to Archive, then republish the NOC hub)
Data: cert collector (cert_* metrics, hourly; domain registrations daily) from the sites in the Master Products workbook,
plus the blackbox exporter's probes of the Kubernetes ingress hosts (probe_ssl_earliest_cert_expiry)."""
import json

PROM = {"type": "prometheus", "uid": "PBFA97CFB590B2093"}
R = 'role=~"$cert_role"'                                      # role picker
DAYS = f'(max by (host) (cert_expiry_timestamp{{{R}}}) - time()) / 86400'
BB = '{job=~".*blackbox.*"}'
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


BAD = steps(None, "green", 1, "red")
WARN = steps(None, "green", 1, "orange")


def tile(name, expr, st, desc, unit="short", novalue="0", w=3, link=None):
    P.append({"id": nid(), "type": "stat", "title": "", "description": desc, "datasource": PROM, "gridPos": place(w, 4),
              "targets": [{"refId": "A", "datasource": PROM, "expr": expr, "instant": True, "legendFormat": name}],
              "fieldConfig": {"defaults": {"unit": unit, "decimals": 0, "noValue": novalue, "color": {"mode": "thresholds"},
                                           "thresholds": {"mode": "absolute", "steps": st},
                                           **({"links": [{"title": "Show the list", "url": link}]} if link else {})}, "overrides": []},
              "options": {"colorMode": "background", "graphMode": "none", "textMode": "value_and_name", "justifyMode": "center",
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})


def text(md, h=3):
    P.append({"id": nid(), "type": "text", "title": "", "gridPos": place(24, h), "options": {"mode": "markdown", "content": md}})


STATUS_MAP = [{"type": "value", "options": {
    "OK": {"text": "OK", "color": "green", "index": 0}, "Expired": {"text": "Expired", "color": "red", "index": 1},
    "Name mismatch": {"text": "Name mismatch", "color": "red", "index": 2}, "Untrusted": {"text": "Untrusted", "color": "orange", "index": 3},
    "No HTTPS": {"text": "No HTTPS", "color": "#8e8e8e", "index": 4}, "Timeout": {"text": "Timeout", "color": "orange", "index": 5},
    "DNS not found": {"text": "DNS not found", "color": "#8e8e8e", "index": 6}}}]
DAYS_ST = steps(None, "red", 7, "orange", 30, "yellow", 60, "green")


def ov(name, props): return {"matcher": {"id": "byName", "options": name}, "properties": props}
def width(w): return {"id": "custom.width", "value": w}
def colour(): return {"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}}


def table(title, desc, targets, rename, order, overrides, novalue, sort="Days left", h=12, exclude=()):
    excl = {"Time": True, **{f"Time {i}": True for i in range(1, 9)}, **{k: True for k in exclude}}
    P.append({"id": nid(), "type": "table", "title": title, "description": desc, "datasource": PROM, "gridPos": place(24, h),
              "targets": targets,
              "transformations": [{"id": "merge", "options": {}},
                                  {"id": "organize", "options": {"excludeByName": excl, "renameByName": rename,
                                                                 "indexByName": {k: i for i, k in enumerate(order)}}},
                                  {"id": "filterFieldsByName", "options": {"include": {"names": [rename.get(k, k) for k in order]}}}],
              "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": False},
                          "sortBy": [{"displayName": sort, "desc": False}] if sort else []},
              "fieldConfig": {"defaults": {"custom": {"align": "left", "filterable": True, "cellOptions": {"type": "auto"}}, "noValue": novalue},
                              "overrides": overrides}})


HOST_LINK = ov("Site", [{"id": "links", "value": [{"title": "Open ${__value.raw}", "url": "https://${__value.raw}", "targetBlank": True}]}, width(260)])
COMMON_OV = [HOST_LINK,
             ov("Days left", [colour(), {"id": "thresholds", "value": {"mode": "absolute", "steps": DAYS_ST}}, {"id": "decimals", "value": 0},
                              {"id": "noValue", "value": "-"}, width(90)]),
             ov("Status", [colour(), {"id": "mappings", "value": STATUS_MAP}, width(120)]),
             ov("Expires", [{"id": "unit", "value": "time:YYYY-MM-DD"}, width(105)]),
             ov("Workbook says", [{"id": "unit", "value": "time:YYYY-MM-DD"}, width(115)]),
             ov("Role", [width(85)])]


def cert_targets(only=None):
    """Queries for the certificate tables; only = PromQL that limits the hosts (joined with 'and on (host)')."""
    f = (lambda e: f'({e}) and on (host) ({only})') if only else (lambda e: e)
    return [q("A", f(DAYS)),
            q("B", f(f'max by (host) (cert_expiry_timestamp{{{R}}}) * 1000')),
            q("C", f(f'max by (host, status, issuer, error) (cert_status_info{{{R}}})')),
            q("D", f(f'max by (host, role, products, owner, hosting, ssl_supplier) (cert_target_info{{{R}}})')),
            q("E", f(f'max by (host) (cert_workbook_expiry_timestamp) * 1000 and on (host) cert_target_info{{{R}}}'))]


RENAME = {"host": "Site", "Value #A": "Days left", "Value #B": "Expires", "status": "Status", "issuer": "Issued by", "role": "Role",
          "products": "Product", "owner": "Owner", "hosting": "Hosting", "ssl_supplier": "Renewed via", "Value #E": "Workbook says", "error": "Detail"}

# ================================================================ Overview
row("Overview - website certificates")
text("""Every website and domain in the **Master Products** workbook (owner Chris Parker), checked hourly the way a browser sees it: the certificate's expiry date, whether it is for the right name, and whether it is trusted. Domain registrations are checked daily with the registries.
**Reminders**: everything due within 30 days is listed in the NOC morning digest email (weekdays 07:50) - no separate alert emails. Kubernetes ingress sites are also probed every minute by the blackbox exporter (bottom of this tab). The list comes from the workbook. **If a site is missing, add it to the workbook** and refresh the list (see *How to read this tab*).""", h=4)
newline()
tile("Expired", z(f'count(({DAYS}) <= 0)'), BAD, "Sites whose certificate has expired: visitors get a full-page security warning. Includes old ones (alerts stop 7 days after expiry). Renew, or mark the site retired in the workbook.")
tile("Within 7 days", z(f'count(({DAYS}) > 0 and ({DAYS}) <= 7)'), BAD, "Certificates expiring within a week. Renew now.")
tile("Within 30 days", z(f'count(({DAYS}) > 7 and ({DAYS}) <= 30)'), WARN, "Certificates expiring in 8-30 days. Manual renewals (Fasthosts, GoDaddy) should be under way.")
tile("Within 90 days", z(f'count(({DAYS}) > 30 and ({DAYS}) <= 90)'), steps(None, "green", 1, "yellow"), "Certificates expiring in 31-90 days - plan the renewal.")
tile("Not trusted", z(f'count(cert_status_info{{{R}, status=~"Name mismatch|Untrusted"}})'), BAD,
     "Certificates a browser rejects even though they are in date: issued for a different name, self-signed, or missing an intermediate certificate.")
tile("No HTTPS", z(f'count(cert_status_info{{{R}, status=~"No HTTPS|Timeout|DNS not found"}})'), WARN,
     "Hosts with no certificate at all: nothing on port 443, no answer, or the name doesn't resolve. Usual for parked or forwarded domains; for a live website it is a problem.")
tile("Domains due < 60 days", z('count((max by (domain) (cert_domain_expiry_timestamp) - time()) / 86400 < 60 and on (domain) max by (domain) (cert_domain_info{domain_status!~"(?i)expiring|expired|transferred"}))'),
     WARN, "Domain registrations we are keeping that expire within 60 days (from the registry, not the workbook). If a domain lapses every site and email on it stops.")
tile("Sites checked", z(f'count(cert_target_info{{{R}}})'), steps(None, "blue"), "Hosts from the workbook the checker tests (websites, redirect domains and parked domains).")
newline()
tile("Checker last ran", 'time() - max(cert_collector_last_run_timestamp)', steps(None, "green", 10800, "red"),
     "How long ago the certificate checker ran (hourly). Red = it has stopped: kubectl -n monitoring get jobs | grep cert.", unit="s", novalue="never", w=4)
tile("Domain check last ran", 'time() - max(certdomains_collector_last_run_timestamp)', steps(None, "green", 129600, "red"),
     "How long ago the domain registration check ran (daily at 06:47).", unit="s", novalue="never", w=4)
P.append({"id": nid(), "type": "timeseries", "title": "Sites by certificate state", "datasource": PROM, "gridPos": place(16, 8),
          "description": "Number of checked hosts in each state over time. A step up in Expired or Not trusted shows when something broke.",
          "targets": [{"refId": "A", "datasource": PROM, "expr": 'max by (status) (cert_checks)', "legendFormat": "{{status}}", "range": True, "instant": False}],
          "fieldConfig": {"defaults": {"unit": "short", "min": 0, "decimals": 0, "custom": {"lineWidth": 2, "fillOpacity": 0, "showPoints": "never"}},
                          "overrides": [ov(s, [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]) for s, c in
                                        (("OK", "green"), ("Expired", "red"), ("Name mismatch", "dark-red"), ("Untrusted", "orange"),
                                         ("No HTTPS", "#8e8e8e"), ("Timeout", "yellow"), ("DNS not found", "#5a5a5a"))]},
          "options": {"legend": {"displayMode": "table", "placement": "right", "calcs": ["lastNotNull"]}, "tooltip": {"mode": "multi", "sort": "desc"}}})

# ================================================================ Needs attention
ATT = f'(max by (host) (cert_status_info{{{R}, status!="OK"}}) or max by (host) (cert_status_info{{{R}}} and on (host) (({DAYS}) <= 30)))'
row("Needs attention - expired, expiring within 30 days or not working")
table("Needs attention", "Hosts that are expired, expire within 30 days, are not trusted or have no HTTPS - soonest first. Click a site to open it. "
      "Renewed via = who supplies the certificate (from the workbook). Detail = what the browser check said.",
      cert_targets(ATT), RENAME, ["host", "Value #A", "Value #B", "status", "role", "products", "owner", "ssl_supplier", "error"],
      COMMON_OV + [ov("Detail", [width(320)])], "Nothing needs attention - all certificates are valid for 30+ days", h=12)

# ================================================================ All
row("All website certificates - soonest first")
table("All checked sites", "Every host the checker tests, soonest expiry first. Workbook says = the SSL expiry date recorded in the Master Products workbook: "
      "if it differs from Expires the workbook is out of date (or the certificate was renewed).",
      cert_targets(), RENAME, ["host", "Value #A", "Value #B", "status", "issuer", "role", "products", "owner", "hosting", "ssl_supplier", "Value #E"],
      COMMON_OV + [ov("Issued by", [width(150)])], "No data - is the cert collector running?", h=16)

# ================================================================ Domains
row("Domain registrations")
table("Domain registrations - soonest first",
      "Registry expiry date of every domain we still hold (RDAP, daily). Domain status is the workbook's: domains marked Expiring are being let go and do not alert. "
      "Workbook says = the expiry date in the workbook. RDAP = 'ok' or why the registry lookup failed (some registries, e.g. .eu, have no public RDAP).",
      [q("A", '(max by (domain) (cert_domain_expiry_timestamp) - time()) / 86400'), q("B", 'max by (domain) (cert_domain_expiry_timestamp) * 1000'),
       q("C", 'max by (domain, registrar, domain_status, rdap) (cert_domain_info)'), q("D", 'max by (domain) (cert_domain_workbook_expiry_timestamp) * 1000')],
      {"domain": "Domain", "Value #A": "Days left", "Value #B": "Expires", "registrar": "Registrar", "domain_status": "Workbook status",
       "Value #D": "Workbook says", "rdap": "RDAP"},
      ["domain", "Value #A", "Value #B", "registrar", "domain_status", "Value #D", "rdap"],
      [ov("Days left", [colour(), {"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, "red", 14, "orange", 60, "green")}},
                        {"id": "decimals", "value": 0}, {"id": "noValue", "value": "-"}, width(90)]),
       ov("Expires", [{"id": "unit", "value": "time:YYYY-MM-DD"}, width(105)]), ov("Workbook says", [{"id": "unit", "value": "time:YYYY-MM-DD"}, width(115)]),
       ov("Domain", [width(240)])],
      "No data yet - the domain check runs daily at 06:47 (or run it now: see How to read this tab)", h=12)

# ================================================================ Kubernetes ingress (blackbox)
row("Kubernetes ingress sites (blackbox exporter)")
table("Ingress host certificates", "Every Kubernetes ingress host, probed every minute by the blackbox exporter (cert-manager renews these automatically). "
      "'Fake Certificate' = the ingress is serving its placeholder instead of a real certificate. Alerts: website-alerts.yaml.",
      [q("A", f'min by (instance) ((probe_ssl_earliest_cert_expiry{BB} - time()) / 86400)'),
       q("B", f'min by (instance) (probe_ssl_earliest_cert_expiry{BB}) * 1000'),
       q("C", f'max by (instance, issuer) (probe_ssl_last_chain_info{BB})'),
       q("D", f'max by (instance) (probe_success{BB})')],
      {"instance": "Site", "Value #A": "Days left", "Value #B": "Expires", "issuer": "Issued by", "Value #D": "Up"},
      ["instance", "Value #A", "Value #B", "issuer", "Value #D"],
      [ov("Site", [width(320), {"id": "links", "value": [{"title": "Open", "url": "${__value.raw}", "targetBlank": True}]}]),
       ov("Days left", [colour(), {"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, "red", 7, "orange", 14, "green")}},
                        {"id": "decimals", "value": 0}, width(90)]),
       ov("Expires", [{"id": "unit", "value": "time:YYYY-MM-DD"}, width(105)]),
       ov("Up", [colour(), {"id": "mappings", "value": [{"type": "value", "options": {"1": {"text": "UP", "color": "green"}, "0": {"text": "DOWN", "color": "red"}}}]}, width(70)])],
      "No blackbox probes found", h=12)

# ================================================================ Not checked (collapsed)
skipped = {"id": nid(), "type": "table", "title": "In the workbook but not checked", "datasource": PROM, "gridPos": {"x": 0, "y": Yp[0] + 1, "w": 24, "h": 12},
           "description": "Hosts in the Master Products workbook the checker deliberately skips: retired / killed / transferred products, expired or transferred domains, "
                          "and third-party services whose certificate is not ours (Google Play, Twitter, SharePoint, Ciphr...). If one of these is really live, fix its status in the workbook.",
           "targets": [q("A", 'max by (host, role, reason, products, owner) (cert_skipped_info)')],
           "transformations": [{"id": "organize", "options": {"excludeByName": {"Time": True, "Value": True},
                                                              "renameByName": {"host": "Host", "role": "Kind", "reason": "Why not checked", "products": "Product", "owner": "Owner"},
                                                              "indexByName": {"host": 0, "role": 1, "reason": 2, "products": 3, "owner": 4}}}],
           "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": False}, "sortBy": [{"displayName": "Kind", "desc": False}]},
           "fieldConfig": {"defaults": {"custom": {"align": "left", "filterable": True}, "noValue": "Nothing skipped"}, "overrides": []}}
row("Not checked - retired, transferred or third-party", collapsed=True, panels=[skipped])

HELP = """**Where the list comes from.** `build_cert_targets.py` reads Chris Parker's *Master Products* workbook: the *Live URL* of every LIVE / Redirect product (Master List) and every domain we still hold (Domain names and SSL: Keeping, Redirect, Expiring). Paths are ignored (`www.cabi.org/PRA-Tool` is checked as `www.cabi.org`).
**Role**: *Website* = a live site or main domain (all alerts) · *Redirect* = forwarding domain (expiry alerts only) · *Parked* = bought to stop someone else getting it (dashboard only).

**Status**: OK · Expired · Name mismatch (certificate is for another name) · Untrusted (self-signed / missing intermediate) · No HTTPS (nothing on 443) · Timeout · DNS not found. The check runs from the Kubernetes cluster, so internal-only names resolve the way they do on the office network.

**Refreshing the list** after the workbook changes - on the PC: `cd C:\\scripts\\Certificates` then `python build_cert_targets.py "<path>\\Master Products.xlsx"`, copy `cert-targets.csv` to the master and run `./install-certs.sh --targets`.
**Run the checks now**: `kubectl -n monitoring create job --from=cronjob/cert-collector cert-now` (domains: `--from=cronjob/cert-domains-collector`).

**Reminders**: the NOC morning digest (weekdays 07:50) has a *Certificates and domains* section - everything expiring within 30 days, expired in the last 30 days, not trusted, or a domain due within 30 days. Expired, under 7 days or not trusted = red. **Alerts** (`certs-alerts.yaml`) are dashboard / NOC wall only (severity info, never emailed); only the checker-stopped alerts are warnings. Hosts already probed by the blackbox exporter are left out of the expiry alerts (website-alerts.yaml covers them)."""
row("How to read this tab", collapsed=True, panels=[{"id": nid(), "type": "text", "title": "", "gridPos": {"x": 0, "y": Yp[0] + 1, "w": 24, "h": 11},
                                                     "options": {"mode": "markdown", "content": HELP}}])

dash = {"uid": "cabi-certificates", "title": "Certificates", "tags": ["cabi", "websites", "certificates", "noc"],
        "timezone": "browser", "schemaVersion": 39, "version": 1, "editable": True, "refresh": "15m", "time": {"from": "now-30d", "to": "now"},
        "links": [{"title": "NOC", "url": "/d/cabi-hub-noc", "type": "link"}],
        "templating": {"list": [{"name": "cert_role", "label": "Role", "type": "query", "datasource": PROM,
                                 "query": {"query": "label_values(cert_target_info, role)", "refId": "cert_role"},
                                 "definition": "label_values(cert_target_info, role)", "refresh": 2, "includeAll": True, "multi": True,
                                 "allValue": ".*", "current": {"selected": True, "text": ["All"], "value": ["$__all"]}, "sort": 1}]},
        "annotations": {"list": []}, "panels": P}
json.dump(dash, open("certificates-dashboard.json", "w"), indent=2, ensure_ascii=False)
print(len(P), "panels written to certificates-dashboard.json")

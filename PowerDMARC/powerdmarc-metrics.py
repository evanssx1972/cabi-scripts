#!/usr/bin/env python3
"""PowerDMARC -> Pushgateway (job="powerdmarc") for the SOC hub's Email tab. Read-only (GET only).
Env (file /etc/cabi/powerdmarc.env, Secret powerdmarc-collector-creds):  POWERDMARC_TOKEN=<personal access token, read-only>
   python3 powerdmarc-metrics.py --debug     print the metrics instead of pushing
Covers, per domain over the last 7 days: mail volume by DMARC status (compliant / failed / forwarded), DMARC pass rate,
every sending source with its volume and pass / fail counts, the countries failing mail comes from, the published DMARC
policy (looked up in DNS via dns.google), whether PowerDMARC thinks the record is correct, and the PowerDMARC audit log.
PowerDMARC sits behind Cloudflare, which blocks the default Python user agent (error 1010) - requests identify as curl."""
import json, os, re, ssl, sys, time, urllib.error, urllib.parse, urllib.request
from datetime import date, datetime, timedelta, timezone

ENVF = os.environ.get("ENVF", os.path.join(os.environ.get("CRED_DIR", "/etc/cabi"), "powerdmarc.env"))
if os.path.exists(ENVF):
    for line in open(ENVF):
        line = line.strip().replace("\r", "")
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1); os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))
TOK = os.environ.get("POWERDMARC_TOKEN", "")
if not TOK: raise SystemExit("POWERDMARC_TOKEN is needed (powerdmarc.env)")
BASE = os.environ.get("POWERDMARC_URL", "https://app.powerdmarc.com/api/v1").rstrip("/")
DOH = os.environ.get("DOH_URL", "https://dns.google/resolve")
PG = os.environ.get("PUSHGATEWAY_URL", "http://pushgateway.monitoring.svc:9091")
DAYS = int(os.environ.get("POWERDMARC_DAYS", "7"))
PAUSE = float(os.environ.get("POWERDMARC_PAUSE", "2"))         # PowerDMARC asks for ~2s between calls
DEBUG = "--debug" in sys.argv
CTX = ssl.create_default_context()
OUT, ERR, START = [], [], time.time()

def log(*a): print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), *a, file=sys.stderr)

def http(url, auth=True):
    h = {"Accept": "application/json", "User-Agent": "curl/8.5.0"}
    if auth: h["Authorization"] = f"Bearer {TOK}"
    for attempt in range(4):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers=h), context=CTX, timeout=90) as r:
                return json.loads(r.read() or b"null")
        except urllib.error.HTTPError as e:
            if e.code == 429 and attempt < 3: time.sleep(float(e.headers.get("Retry-After", 10))); continue
            if e.code in (401, 403) and auth and "/domains" in url: raise SystemExit(f"PowerDMARC refused the token (HTTP {e.code}) - expired, revoked or missing permission?")
            ERR.append(f"{url.split('?')[0].replace(BASE, '')}: HTTP {e.code}"); log("WARN", url.split("?")[0], "HTTP", e.code, e.read()[:150])
            return None
        except Exception as e:
            ERR.append(f"{url.split('?')[0].replace(BASE, '')}: {e}"); log("WARN", url.split("?")[0], e); return None
    return None

def get(path, params=None, max_pages=20):
    """GET a list; follows PowerDMARC's Laravel-style pagination (links.next / meta.last_page)."""
    q = dict(params or {}); q.setdefault("per_page", 100)
    url = f"{BASE}{path}?" + urllib.parse.urlencode(q); rows, n = [], 0
    while url and n < max_pages:
        body = http(url); n += 1; time.sleep(PAUSE)
        if body is None: return rows if rows else None
        data = body.get("data") if isinstance(body, dict) else body
        rows += data if isinstance(data, list) else ([data] if isinstance(data, dict) else [])
        meta, links = (body.get("meta") or {}) if isinstance(body, dict) else {}, (body.get("links") or {}) if isinstance(body, dict) else {}
        if meta and meta.get("current_page", 1) < meta.get("last_page", 1):
            q["page"] = meta["current_page"] + 1; url = f"{BASE}{path}?" + urllib.parse.urlencode(q)
        else: url = None
    return rows

def esc(v): return str(v if v is not None else "").replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")[:150]
def m(name, labels, value):
    if value is None: return
    try: value = float(value)
    except (TypeError, ValueError): return
    lab = ",".join('%s="%s"' % (k, esc(v)) for k, v in labels.items())
    OUT.append("powerdmarc_%s{%s} %s" % (name, lab, ("%d" % value) if value == int(value) else ("%.3f" % value).rstrip("0")))
def num(v):
    try: return float(v)
    except (TypeError, ValueError): return 0.0

def dmarc_policy(domain):
    """Published DMARC record via DNS-over-HTTPS: returns dict(p, sp, pct, rua) or None."""
    body = http(f"{DOH}?" + urllib.parse.urlencode({"name": f"_dmarc.{domain}", "type": "TXT"}), auth=False)
    for a in (body or {}).get("Answer", []) or []:
        txt = (a.get("data") or "").replace('" "', "").strip('"')
        if txt.lower().startswith("v=dmarc1"):
            tags = {k.strip().lower(): v.strip() for k, v in (t.split("=", 1) for t in txt.split(";") if "=" in t)}
            return {"p": tags.get("p", "none").lower(), "sp": tags.get("sp", tags.get("p", "none")).lower(), "pct": tags.get("pct", "100"), "rua": "yes" if tags.get("rua") else "no"}
    return {"p": "missing", "sp": "missing", "pct": "0", "rua": "no"} if body is not None else None

to_d, from_d = date.today(), date.today() - timedelta(days=DAYS)
win = {"from": from_d.isoformat(), "to": to_d.isoformat()}
domains = get("/domains") or []
if not domains: raise SystemExit("No domains returned - check the token's Domains permission")
LEVEL = {"none": 0, "quarantine": 1, "reject": 2}

for d in domains:
    did, dom = d.get("id"), d.get("name") or str(d.get("id"))
    D = {"domain": dom}
    m("domain_info", {**D, "id": did, "record_correct": "yes" if d.get("is_dmarc_record_correct") else "NO",
                      "setup_complete": "yes" if d.get("is_setup_completed") else "no"}, 1)
    m("domain_record_correct", D, 1 if d.get("is_dmarc_record_correct") else 0)
    pol = dmarc_policy(dom)
    if pol:
        m("dmarc_policy", {**D, "p": pol["p"], "sp": pol["sp"], "pct": pol["pct"], "rua": pol["rua"]}, LEVEL.get(pol["p"], -1))
    # sending sources, by DMARC status
    tot_vol = tot_pass = 0
    for status in ("compliant", "failed", "forwarded"):
        rows = get("/reports/aggregate/per-sending-source", {"domain_id": did, "status": status, **win})
        if rows is None: continue
        vol = sum(num(r.get("volume")) for r in rows); tot_vol += vol; tot_pass += sum(num(r.get("policy_dmarc_pass_count")) for r in rows)
        m("volume", {**D, "status": status}, vol)
        for r in sorted(rows, key=lambda r: -num(r.get("volume")))[:40]:
            L = {**D, "status": status, "source": r.get("org") or r.get("sending_source") or "unknown"}
            m("source_volume", L, r.get("volume"))
            m("source_dmarc_fail", L, r.get("policy_dmarc_fail_count"))
            m("source_spf_align_percent", L, r.get("policy_spf_align_percentage"))
            m("source_dkim_align_percent", L, r.get("policy_dkim_align_percentage"))
            if status == "failed":     # what receivers did with the failing mail
                for act in ("none", "quarantine", "reject"):
                    m("source_failed_disposition_percent", {**L, "action": act}, r.get(f"policy_dmarc_{act}_percentage"))
    m("volume_total", D, tot_vol); m("dmarc_pass", D, tot_pass)
    if tot_vol: m("dmarc_pass_percent", D, round(100 * tot_pass / tot_vol, 2))
    # where failing mail comes from
    rows = get("/reports/aggregate/per-country", {"domain_id": did, "status": "failed", **win}, max_pages=2)
    for r in sorted(rows or [], key=lambda r: -num(r.get("volume")))[:15]:
        m("failed_country_volume", {**D, "country": r.get("country_name") or "unknown", "code": r.get("country_code") or ""}, r.get("volume"))

# who did what in PowerDMARC
for a in (get("/audit-logs", win, max_pages=5) or [])[:100]:
    try: ts = datetime.strptime(a.get("created_at", ""), "%Y-%m-%d %H:%M:%S").replace(tzinfo=timezone.utc).timestamp()
    except ValueError: continue
    m("audit_timestamp", {"user": (a.get("user_name") or "").replace("  ", " "), "action": a.get("action") or "", "ip": a.get("ip_address") or "",
                          "as_user": a.get("a_username") or "", "detail": a.get("other") or ""}, int(ts))

m("domains", {}, len(domains)); m("window_days", {}, DAYS)
m("up", {}, 1); m("collector_errors", {}, len(ERR)); m("collector_duration_seconds", {}, round(time.time() - START, 1))
m("collector_last_run_timestamp", {}, int(time.time()))
seen, lines = set(), []
for l in OUT:
    k = l.rsplit(" ", 1)[0]
    if k not in seen: seen.add(k); lines.append(l)
body = "\n".join(lines) + "\n"
if DEBUG or PG == "none":
    print(body); log(f"{len(lines)} metrics, {len(ERR)} errors" + (": " + "; ".join(ERR[:5]) if ERR else "")); sys.exit(0)
try:
    urllib.request.urlopen(urllib.request.Request(f"{PG}/metrics/job/powerdmarc", data=body.encode(), method="PUT"), timeout=30).read()
    log(f"pushed {len(lines)} PowerDMARC metrics for {len(domains)} domains, {len(ERR)} errors")
except Exception as e: log("WARNING: push failed:", e); sys.exit(1)

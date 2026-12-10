#!/usr/bin/env python3
"""PowerDMARC API discovery - read-only. Run on kubernetes-master-01:   python3 ~/powerdmarc/powerdmarc-discover.py
First run asks for a PowerDMARC Personal Access Token (hidden) and saves it to ~/.config/cabi/powerdmarc.env (only you can read it).
Prints: the API endpoints PowerDMARC publishes (from its Swagger / OpenAPI spec), your domains, and one test call per report
type for one domain over the last 7 days - field names only, no report contents. Paste the output back to build the collector.
Token: PowerDMARC > API Settings > Personal Access Tokens > Generate. Give it READ permissions only (domains, reports, audit logs)."""
import getpass, json, os, ssl, sys, time, urllib.error, urllib.parse, urllib.request
from datetime import date, timedelta

ENVF = os.path.expanduser("~/.config/cabi/powerdmarc.env")
HOST = "https://app.powerdmarc.com"
if "--token" in sys.argv or not os.path.exists(ENVF):
    t = getpass.getpass("PowerDMARC Personal Access Token (input hidden): ").strip()
    os.makedirs(os.path.dirname(ENVF), exist_ok=True)
    with os.fdopen(os.open(ENVF, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f: f.write(f"POWERDMARC_TOKEN={t}\n")
    print(f"Saved to {ENVF}")
TOK = next(l.split("=", 1)[1].strip() for l in open(ENVF) if l.startswith("POWERDMARC_TOKEN="))
CTX = ssl.create_default_context()

def call(path, params=None, auth=True):
    url = path if path.startswith("http") else HOST + path
    if params: url += "?" + urllib.parse.urlencode(params)
    h = {"Accept": "application/json"}
    if auth: h["Authorization"] = f"Bearer {TOK}"
    try:
        with urllib.request.urlopen(urllib.request.Request(url, headers=h), context=CTX, timeout=60) as r:
            b = r.read(); return r.status, (json.loads(b) if b[:1] in (b"{", b"[") else b[:200].decode("utf-8", "replace"))
    except urllib.error.HTTPError as e: return e.code, e.read()[:300].decode("utf-8", "replace")
    except Exception as e: return 0, str(e)

def shape(o, depth=0):
    """field names and types only - no values"""
    if isinstance(o, dict): return {k: shape(v, depth + 1) if depth < 3 else type(v).__name__ for k, v in list(o.items())[:40]}
    if isinstance(o, list): return [shape(o[0], depth + 1)] if o else []
    return type(o).__name__

print("== 1. Published API endpoints (OpenAPI spec)")
spec = None
for p in ["/v3/api-docs", "/v3/api-docs/end-user", "/v2/api-docs", "/api-docs", "/swagger-ui/swagger-config", "/v3/api-docs/swagger-config"]:
    code, body = call(p, auth=False)
    if code != 200: code, body = call(p)
    if code == 200 and isinstance(body, dict):
        if "paths" in body: spec = body; print(f"   spec found at {p}"); break
        for u in body.get("urls", []) or []:                       # swagger-config lists the real spec URLs
            c2, b2 = call(u.get("url", ""))
            if c2 == 200 and isinstance(b2, dict) and "paths" in b2: spec = b2; print(f"   spec found at {u.get('url')} ({u.get('name')})"); break
        if spec: break
if spec:
    keep = ("domain", "report", "aggregate", "forensic", "audit", "alert", "score", "health", "timeline", "spoof", "threat", "dns", "blacklist", "reputation", "tls")
    for path, ops in sorted(spec["paths"].items()):
        if not any(k in path.lower() for k in keep): continue
        for meth, op in ops.items():
            if meth.lower() != "get": continue
            ps = [f"{p.get('name')}{'*' if p.get('required') else ''}:{(p.get('schema') or {}).get('type', '')}{'=' + str((p.get('schema') or {}).get('enum')) if (p.get('schema') or {}).get('enum') else ''}"
                  for p in op.get("parameters", []) if p.get("in") in ("query", "path")]
            print(f"   GET {path}   {', '.join(ps)}   - {(op.get('summary') or '')[:70]}")
else:
    print("   no spec found at the usual addresses - will use the endpoints in PowerDMARC's integration guides")

print("\n== 2. Domains")
code, body = call("/api/v1/domains")
print(f"   HTTP {code}")
if code == 401 or code == 403: sys.exit("   The token was rejected - check it was copied fully and has read permission for domains. Re-run with --token.")
items = body if isinstance(body, list) else next((body[k] for k in ("data", "domains", "items", "content", "results") if isinstance(body, dict) and isinstance(body.get(k), list)), [])
print(f"   response shape: {json.dumps(shape(body))[:900]}")
print(f"   {len(items)} domain(s) on the first page: " + ", ".join(str(d.get("domain_name") or d.get("name") or d.get("domain") or d.get("id")) for d in items[:30] if isinstance(d, dict)))

if items:
    d0 = items[0]; did = d0.get("id") or d0.get("domain_id"); dname = d0.get("domain_name") or d0.get("name") or d0.get("domain")
    end, start = date.today(), date.today() - timedelta(days=7)
    print(f"\n== 3. Test calls for {dname} (id {did}), {start} to {end} - field names only")
    tries = [("/api/v1/reports/aggregate/per-sending-source", {"domain_id": did, "status": "failed", "date_from": start, "date_to": end}),
             ("/api/v1/reports/aggregate/per-sending-source", {"domainId": did, "status": "failed", "startDate": start, "endDate": end}),
             (f"/api/v1/domains/{did}/reports", {"date_from": start, "date_to": end}),
             (f"/api/v1/domains/{did}", None),
             ("/api/v1/audit-logs", {"date_from": start, "date_to": end})]
    for path, params in tries:
        code, body = call(path, params); time.sleep(2)
        print(f"   GET {path} {list((params or {}).keys())} -> HTTP {code}")
        print(f"       {json.dumps(shape(body))[:700] if code == 200 else str(body)[:200]}")
print("\nDone - paste all of this back to Claude.")

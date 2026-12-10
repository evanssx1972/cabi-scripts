#!/usr/bin/env bash
# Adds (or updates) one Grafana "Microsoft SQL Server" data source per server in sql-servers.txt, named "SQL - <name>",
# uid mssql-<name>. The SQL Server dashboard's "Live" section uses them for running queries, blocking, top queries,
# missing indexes and job failure messages (live DMV queries, nothing stored).
#   ~/scripts/sql/add-grafana-sql-datasources.sh
# Needs ~/.config/cabi/grafana.env (GRAFANA_URL, GRAFANA_TOKEN - service account with Admin role, data sources need it)
# and ~/.config/cabi/sql-monitor.env (SQLMON_USER, SQLMON_PASSWORD) - same read-only login as the exporter.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
C="${CABI_ENV_DIR:-$HOME/.config/cabi}"
set -a; . "$C/grafana.env"; . "$C/sql-monitor.env"; set +a
export LIST="${SQL_SERVERS:-$DIR/sql-servers.txt}"
python3 - <<'PY'
import json, os, ssl, sys, urllib.request, urllib.error
G, T = os.environ['GRAFANA_URL'].rstrip('/'), os.environ['GRAFANA_TOKEN']
ctx = ssl._create_unverified_context() if '-k' in os.environ.get('CURL_OPTS', '') else None
def api(method, path, body=None):
    req = urllib.request.Request(G + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={'Authorization': 'Bearer ' + T, 'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, context=ctx, timeout=60) as r: return r.status, json.loads(r.read() or b'{}')
    except urllib.error.HTTPError as e:
        try: return e.code, json.loads(e.read() or b'{}')
        except Exception: return e.code, {}

# plugin id: core "mssql" (older) or "grafana-mssql-datasource" (newer builds)
_, plugins = api('GET', '/api/plugins?type=datasource')
ids = [p['id'] for p in plugins if 'mssql' in p['id']] if isinstance(plugins, list) else []
ptype = 'mssql' if 'mssql' in ids else (ids[0] if ids else 'mssql')
print(f"Grafana SQL Server plugin id: {ptype}" + ("" if ptype == 'mssql' else "   <-- rebuild the dashboard with:  python3 build_sql_dashboard.py --mssql-type " + ptype))

user, pw = os.environ['SQLMON_USER'], os.environ['SQLMON_PASSWORD']
ad = '\\' in user
for n, line in enumerate(open(os.environ['LIST']), 1):
    line = line.split('#', 1)[0].strip()
    if not line: continue
    p = line.split(); name, addr = p[0].lower(), p[1]
    url = addr if (':' in addr or '\\' in addr) else addr + ':1433'   # host\INSTANCE: SQL Browser finds the port
    ds = {"name": f"SQL - {name}", "uid": f"mssql-{name}", "type": ptype, "access": "proxy", "url": url, "user": user,
          "jsonData": {"database": "master", "encrypt": "true", "tlsSkipVerify": True, "maxOpenConns": 2, "maxIdleConns": 1,
                       "connMaxLifetime": 600, "connectionTimeout": 15,
                       # AD accounts (DOMAIN\\user) too: Grafana's driver signs in with NTLM when the user has a domain prefix.
                       # ("Windows AD: Username + password" is Kerberos and needs /etc/krb5.conf in the Grafana pod.)
                       "authenticationType": "SQL Server Authentication"},
          "secureJsonData": {"password": pw}}
    code, cur = api('GET', f"/api/datasources/uid/mssql-{name}")
    if code == 200:
        ds["id"] = cur["id"]; code, res = api('PUT', f"/api/datasources/uid/mssql-{name}", ds); what = 'updated'
    else:
        code, res = api('POST', '/api/datasources', ds); what = 'added'
    if code not in (200, 201):
        print(f"  {name:<20} FAILED ({code}): {res.get('message', res)}"); continue
    hc, h = api('GET', f"/api/datasources/uid/mssql-{name}/health")
    print(f"  {name:<20} {what:<8} {'OK' if hc == 200 else 'TEST FAILED: ' + str(h.get('message', h))[:150]}")
print("If a test failed: same checks as the exporter (login, firewall 1433 from 10.10.4.0/24)." + (" AD account: NTLM sign-in as " + user if ad else ""))
PY

#!/usr/bin/env bash
# Installs / updates the SQL Server exporter (DBA POC) on the on-prem cluster. Run on kubernetes-master-01 as its.
#   ~/scripts/sql/install-sql-exporter.sh            apply everything and test each server
#   ~/scripts/sql/install-sql-exporter.sh --test     only test (what each server returns now)
# Needs, in ~/scripts/sql:   sql-exporter.yaml, collectors/*.collector.yml, sql-servers.txt (see sql-servers.txt.example)
# and ~/.config/cabi/sql-monitor.env (chmod 600):
#   SQLMON_USER=cabi_monitor              # or 'CABI\svc-sqlmon' for an AD account (NTLM)
#   SQLMON_PASSWORD='...'
# Re-run after editing sql-servers.txt or a collector: it rebuilds the Secret/ConfigMap and restarts the pod.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
NS=monitoring
LIST="${SQL_SERVERS:-$DIR/sql-servers.txt}"
ENV="${CABI_ENV_DIR:-$HOME/.config/cabi}/sql-monitor.env"

test_metrics() {
  echo "== Test: what each SQL Server returns (scrape through a port-forward)"
  kubectl -n $NS port-forward svc/sql-exporter 19399:9399 >/dev/null 2>&1 & PF=$!
  trap 'kill $PF 2>/dev/null || true' RETURN
  sleep 3
  local out; out=$(curl -s --max-time 120 http://127.0.0.1:19399/metrics || true)
  [ -n "$out" ] || { echo "No answer from the exporter - kubectl -n $NS logs deploy/sql-exporter"; return 1; }
  python3 - "$out" <<'PY'
import re, sys
txt = sys.argv[1]
rows = {}
for line in txt.splitlines():
    if line.startswith('#'): continue
    m = re.match(r'^(\w+)\{([^}]*)\}\s+(\S+)', line)
    if not m: continue
    name, labels, val = m.groups()
    lab = dict(re.findall(r'(\w+)="([^"]*)"', labels))
    s = lab.get('server')
    if not s or lab.get('job') != 'mssql': continue
    r = rows.setdefault(s, {'up': '?', 'version': '', 'dbs': 0, 'jobs': 0, 'backups': 0, 'metrics': 0})
    r['metrics'] += 1
    if name == 'up': r['up'] = 'UP' if val == '1' else 'DOWN'
    if name == 'mssql_info': r['version'] = f"{lab.get('version')} {lab.get('product_level')} {lab.get('edition','').split(' (')[0]}"
    if name == 'mssql_database_online': r['dbs'] += 1
    if name == 'mssql_agent_job_last_outcome': r['jobs'] += 1
    if name == 'mssql_backup_age_seconds': r['backups'] += 1
print(f"{'Server':<20} {'State':<6} {'Version':<38} {'DBs':>4} {'Jobs':>5} {'Backup rows':>11} {'Series':>7}")
for s, r in sorted(rows.items()):
    print(f"{s:<20} {r['up']:<6} {r['version']:<38} {r['dbs']:>4} {r['jobs']:>5} {r['backups']:>11} {r['metrics']:>7}")
if any(r['up'] != 'UP' for r in rows.values()):
    print("\nDOWN = cannot log in or connect. Check: kubectl -n monitoring logs deploy/sql-exporter | grep -i error")
    print("  login failed      -> 01-create-monitoring-login.sql not run, wrong password, or server is Windows-auth only")
    print("  i/o timeout       -> firewall: TCP 1433 (or the instance port) from 10.10.4.0/24; named instances also need UDP 1434")
    print("  permission denied -> a GRANT in 01-create-monitoring-login.sql is missing")
PY
  local errs; errs=$(kubectl -n $NS logs deploy/sql-exporter --since=10m 2>/dev/null | grep -i 'level=error' | tail -5 || true)
  [ -z "$errs" ] || { echo; echo "Recent exporter errors:"; echo "$errs"; }
}

if [ "${1:-}" = "--test" ]; then test_metrics; exit; fi

[ -s "$LIST" ] || { echo "Missing $LIST - copy sql-servers.txt.example to sql-servers.txt and add the POC servers"; exit 1; }
[ -s "$ENV" ]  || { echo "Missing $ENV (SQLMON_USER, SQLMON_PASSWORD)"; exit 1; }
[ "$(stat -c %a "$ENV")" = 600 ] || chmod 600 "$ENV"
set -a; . "$ENV"; set +a
: "${SQLMON_USER:?}" "${SQLMON_PASSWORD:?}"
ls "$DIR"/collectors/*.collector.yml >/dev/null

echo "== Building Secret (connection strings) and exporter config from $LIST"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
python3 - "$LIST" "$TMP" <<'PY'
import os, re, sys, json
from urllib.parse import quote
lst, tmp = sys.argv[1], sys.argv[2]
user, pw = os.environ['SQLMON_USER'], os.environ['SQLMON_PASSWORD']
servers = []
for n, line in enumerate(open(lst), 1):
    line = line.split('#', 1)[0].strip()
    if not line: continue
    p = line.split()
    if len(p) < 3: sys.exit(f"{lst} line {n}: need: name address env [host]")
    name, addr, env = p[0].lower(), p[1], p[2].lower()
    host = (p[3] if len(p) > 3 else name).lower()
    if not re.fullmatch(r'[a-z0-9][a-z0-9._-]*', name): sys.exit(f"line {n}: name '{name}' - use letters, digits, . _ - only")
    if name in [s['name'] for s in servers]: sys.exit(f"line {n}: duplicate name {name}")
    inst = ''
    if '\\' in addr: addr, inst = addr.split('\\', 1)
    hostport = addr if ':' in addr else (addr if inst else addr + ':1433')
    dsn = (f"sqlserver://{quote(user, safe='')}:{quote(pw, safe='')}@{hostport}" + (f"/{quote(inst)}" if inst else '') +
           "?database=master&encrypt=true&TrustServerCertificate=true&app+name=cabi-sql-exporter&connection+timeout=15")
    servers.append({'name': name, 'env': env, 'host': host, 'dsn': dsn})
if not servers: sys.exit(f"No servers in {lst}")
# Secret (stringData) - goes straight to kubectl, the file is deleted on exit
with open(f"{tmp}/secret.json", 'w') as f:
    json.dump({"apiVersion": "v1", "kind": "Secret", "type": "Opaque",
               "metadata": {"name": "mssql-exporter-dsn", "namespace": "monitoring", "labels": {"app": "sql-exporter"}},
               "stringData": {s['name']: s['dsn'] for s in servers}}, f)
# exporter config: one job, one static_config per server (so each gets its own host/env labels)
y = ["# Generated by install-sql-exporter.sh - do not edit, edit sql-servers.txt and re-run.",
     "global:",
     "  scrape_timeout: 45s",
     "  scrape_timeout_offset: 1s",
     "  min_interval: 0s",
     "  warmup_delay: 2s",
     "  max_connections: 2",
     "  max_idle_connections: 2",
     "  max_connection_lifetime: 10m",
     "jobs:",
     "  - job_name: mssql",
     "    collectors: [mssql_*]",
     "    enable_ping: true",
     "    static_configs:"]
for s in servers:
    y += [f"      - targets:",
          f"          {s['name']}: 'k8ssecret://mssql-exporter-dsn?key={s['name']}'",
          f"        labels: {{host: '{s['host']}', env: '{s['env']}'}}"]
y += ["collector_files:", "  - /etc/sql_exporter/*.collector.yml", ""]
open(f"{tmp}/sql_exporter.yml", 'w').write("\n".join(y))
for s in servers: print(f"  {s['name']:<20} host={s['host']:<16} env={s['env']}")
PY

kubectl apply -f "$TMP/secret.json"
kubectl -n $NS create configmap sql-exporter-config --from-file=sql_exporter.yml="$TMP/sql_exporter.yml" \
  $(for f in "$DIR"/collectors/*.collector.yml; do printf -- '--from-file=%s ' "$f"; done) \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$DIR/sql-exporter.yaml"
# secrets and config are read at start-up: restart so changes take effect
kubectl -n $NS rollout restart deploy/sql-exporter
kubectl -n $NS rollout status deploy/sql-exporter --timeout=120s

echo "== Waiting 20s for the first collection"; sleep 20
test_metrics
cat <<EOF

Next:
  kubectl replace -f $DIR/mssql-alerts.yaml || kubectl create -f $DIR/mssql-alerts.yaml
  $DIR/add-grafana-sql-datasources.sh          # live views (running queries, blocking, top queries)
  $DIR/publish-sql-dashboard.sh                # dashboard + DBA team access
Prometheus picks the new target up within a minute: up{job="mssql"} in Explore.
EOF

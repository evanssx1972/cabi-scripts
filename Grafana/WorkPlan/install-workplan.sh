#!/usr/bin/env bash
# Installs the IT Operations work plan dashboard on the on-prem cluster (namespace monitoring).
# Run on kubernetes-master-01 from a folder holding the files in Grafana/WorkPlan of it-scripts.
#   ./install-workplan.sh            first install / full update: DB, loader, Grafana data source + dashboard, test load
#   ./install-workplan.sh --update   refresh scripts, dashboard and credentials only (after editing a file)
#   ./install-workplan.sh --load     run the loader once now (forced load) and show the log
# Needs ~/.config/cabi/workplan.env (see README.md). Safe to re-run: database passwords are generated once and kept.
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring; SRC="$HOME/.config/cabi"
FILES=(workplan-loader.py workplan-schema.sql workplan-db-init.sh workplan-k8s.yaml workplan-dashboard.json)
for f in "${FILES[@]}"; do [ -s "$f" ] || { echo "missing ./$f"; exit 1; }; done
[ -s "$SRC/workplan.env" ] || { echo "missing $SRC/workplan.env - see README.md"; exit 1; }
sed -i 's/\r$//' workplan-loader.py workplan-schema.sql workplan-db-init.sh "$SRC/workplan.env"
for k in MS_TENANT_ID MS_CLIENT_ID MS_CLIENT_SECRET SP_SITE_URL; do
  grep -q "^$k=." "$SRC/workplan.env" || { echo "workplan.env has no $k"; exit 1; }
done
# kubectl --from-env-file keeps quotes as part of the value - unlike the other .env files, no quotes here
if grep -qE "^[A-Z_]+=[\"']" "$SRC/workplan.env"; then
  echo "workplan.env: remove the quotes around values (kubectl would keep them as part of the value)"; exit 1
fi

run_test() {
  local j="workplan-loader-test-$(date +%H%M%S)"
  kubectl -n $NS create job "$j" --from=cronjob/workplan-loader --dry-run=client -o json \
    | jq '.spec.template.spec.containers[0].command[2] |= sub("workplan-loader.py$"; "workplan-loader.py --force")' \
    | kubectl apply -f - >/dev/null
  if kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=300s >/dev/null 2>&1; then echo "  load: OK"
  else echo "  load: FAILED"; fi
  kubectl -n $NS logs "job/$j" --tail=30 | sed 's/^/    /'
  kubectl -n $NS delete job "$j" --wait=false >/dev/null
}
[ "${1:-}" = "--load" ] && { echo "== Forced load"; run_test; exit 0; }

echo "== Secret workplan-creds (app registration + SharePoint location)"
kubectl -n $NS create secret generic workplan-creds --from-env-file="$SRC/workplan.env" --dry-run=client -o yaml | kubectl apply -f -

echo "== Secret workplan-db (database passwords - generated once)"
if ! kubectl -n $NS get secret workplan-db >/dev/null 2>&1; then
  kubectl -n $NS create secret generic workplan-db \
    --from-literal=postgres-password="$(openssl rand -hex 24)" \
    --from-literal=loader-password="$(openssl rand -hex 24)" \
    --from-literal=reader-password="$(openssl rand -hex 24)"
else echo "  exists - kept"; fi
READER_PW=$(kubectl -n $NS get secret workplan-db -o jsonpath='{.data.reader-password}' | base64 -d)

echo "== ConfigMaps (loader scripts, DB init)"
kubectl -n $NS create configmap workplan-scripts --from-file=workplan-loader.py --from-file=workplan-schema.sql --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap workplan-db-init --from-file=workplan-db-init.sh --dry-run=client -o yaml | kubectl apply -f -

echo "== Grafana data source + dashboard"
GPOD=$(kubectl -n $NS get pod -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
DSTYPE=grafana-postgresql-datasource
if [ -n "$GPOD" ]; then
  GV=$(kubectl -n $NS exec "$GPOD" -c grafana -- sh -c 'wget -qO- http://localhost:3000/api/health 2>/dev/null || curl -s http://localhost:3000/api/health' | jq -r '.version // empty' || true)
  echo "  Grafana pod $GPOD, version ${GV:-unknown}"
  # the PostgreSQL plugin was renamed in Grafana 10.4 / 11; older versions only know "postgres"
  case "$GV" in [0-9].*|10.[0-3].*) DSTYPE=postgres;; esac
  SIDECARS=$(kubectl -n $NS get pod "$GPOD" -o jsonpath='{.spec.containers[*].name}')
  echo "  containers: $SIDECARS"
  echo "$SIDECARS" | grep -q 'sc-dashboard' || echo "  WARNING: no dashboard sidecar - import workplan-dashboard.json by hand (Dashboards > New > Import)"
  echo "$SIDECARS" | grep -q 'sc-datasource' || echo "  WARNING: no data source sidecar - add the data source by hand (README.md)"
else
  echo "  WARNING: no pod labelled app.kubernetes.io/name=grafana in $NS - the NetworkPolicy and sidecar checks assume kube-prometheus-stack"
fi
DSFILE=$(mktemp); trap 'rm -f "$DSFILE"' EXIT
cat > "$DSFILE" <<EOF
apiVersion: 1
datasources:
  - name: Work plan (PostgreSQL)
    uid: cabi-workplan-pg
    type: $DSTYPE
    access: proxy
    url: workplan-db.monitoring.svc:5432
    user: grafana_reader
    editable: false
    jsonData:
      database: workplan
      sslmode: disable
      postgresVersion: 1700
      maxOpenConns: 5
    secureJsonData:
      password: $READER_PW
EOF
kubectl -n $NS create secret generic workplan-grafana-datasource --from-file=workplan-datasource.yaml="$DSFILE" --dry-run=client -o yaml \
  | kubectl label --local -f - grafana_datasource=1 -o yaml | kubectl apply -f -
jq --arg t "$DSTYPE" 'walk(if type == "object" and .uid? == "cabi-workplan-pg" then .type = $t else . end)' workplan-dashboard.json > workplan-dashboard.deploy.json
kubectl -n $NS create configmap workplan-grafana-dashboard --from-file=workplan-dashboard.json=workplan-dashboard.deploy.json --dry-run=client -o yaml \
  | kubectl label --local -f - grafana_dashboard=1 -o yaml \
  | kubectl annotate --local -f - grafana_folder=CABI -o yaml | kubectl apply -f -
rm -f workplan-dashboard.deploy.json

[ "${1:-}" = "--update" ] && { echo "Updated. The next loader run picks up the new scripts; Grafana reloads the dashboard within a minute."; exit 0; }

echo "== Database, loader CronJob, alert rules"
kubectl apply -f workplan-k8s.yaml
echo "  waiting for workplan-db to be ready..."
kubectl -n $NS rollout status statefulset/workplan-db --timeout=300s

echo "== Test load"
run_test

echo
echo "Dashboard: https://internal-grafana.cabi.org/d/cabi-workplan"
echo "If the panels say 'data source not found', give Grafana a minute to pick up the new data source, then reload."

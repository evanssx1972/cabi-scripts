#!/usr/bin/env bash
# Adds the official Kubernetes CVE feed to Grafana. Run on kubernetes-master-01 from a folder holding:
#   k8s-cve-metrics.sh  k8s-cve-collector.yaml  k8s-cve-panels.json  (and this script)
#   ./install-k8s-cve.sh               collector + alerts + test run + add the panels to the KEV dashboard
#   ./install-k8s-cve.sh --panels-only  just (re)add the panels
# Re-running is safe: the ConfigMap keeps every other collector's script, and the panels are replaced, not duplicated.
# The dashboard is backed up to ~/grafana-backups/ before it is changed.
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring
G=${GRAFANA_URL:-https://internal-grafana.cabi.org}
DASH_TITLE=${DASH_TITLE:-Exploited Vulnerabilities (CISA KEV)}
for f in k8s-cve-metrics.sh k8s-cve-collector.yaml k8s-cve-panels.json; do [ -s "$f" ] || { echo "missing ./$f"; exit 1; }; done
sed -i 's/\r$//' k8s-cve-metrics.sh k8s-cve-collector.yaml k8s-cve-panels.json
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT

if [ "${1:-}" != "--panels-only" ]; then
  echo "== Script into ConfigMap cabi-collector-scripts (other files kept)"
  LIVE=$T/live.json
  kubectl -n $NS get configmap cabi-collector-scripts -o json > "$LIVE"
  kubectl -n $NS create configmap cabi-collector-scripts --from-file=k8s-cve-metrics.sh --dry-run=client -o json \
    | jq --slurpfile live "$LIVE" '.data = (($live[0].data // {}) + .data)' | kubectl apply -f -
  echo "== CronJob k8s-cve-collector + PrometheusRule cabi-k8s-cve-alerts"
  kubectl apply -f k8s-cve-collector.yaml
  echo "== Test run"
  J=k8s-cve-test-$(date +%s)
  kubectl -n $NS create job "$J" --from=cronjob/k8s-cve-collector
  kubectl -n $NS wait --for=condition=complete "job/$J" --timeout=180s || echo "  (not finished/failed - see the log below)"
  kubectl -n $NS logs "job/$J" --tail=20 || true
fi

echo "== Panels on dashboard: $DASH_TITLE"
PW=$(kubectl -n $NS get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)
api() { curl -s --max-time 30 -K <(printf 'user = "admin:%s"\n' "$PW") -H 'Content-Type: application/json' "$@"; }
UID_=${DASH_UID:-$(api "$G/api/search?type=dash-db&limit=5000" | jq -r --arg t "$DASH_TITLE" '[.[] | select(.title == $t)][0].uid // empty')}
[ -n "$UID_" ] || { echo "Dashboard '$DASH_TITLE' not found - set DASH_UID=<uid> and run again with --panels-only"; exit 1; }
api "$G/api/dashboards/uid/$UID_" > "$T/d.json"
jq -e '.dashboard' "$T/d.json" >/dev/null || { echo "could not read dashboard $UID_"; exit 1; }
mkdir -p ~/grafana-backups; B=~/grafana-backups/$UID_-$(date +%Y%m%d-%H%M%S).json; cp "$T/d.json" "$B"; echo "  backup: $B"

jq --slurpfile new k8s-cve-panels.json '
  ($new[0] | map(.title)) as $ours
  | .dashboard.panels |= map(select((.title as $t | $ours | index($t)) | not))           # drop our panels from a previous run
  | ([.dashboard.panels[] | .gridPos | (.y // 0) + (.h // 0)] | max // 0) as $bottom
  | ([.dashboard.panels[] | .id // 0, (.panels // [])[].id // 0] | max // 0) as $maxid
  | .dashboard.panels += ($new[0] | to_entries | map(.value + {id: ($maxid + 1 + .key), gridPos: (.value.gridPos + {y: (.value.gridPos.y + $bottom)})}))
  | {dashboard: .dashboard, folderUid: .meta.folderUid, overwrite: false, message: "Add official Kubernetes CVE feed panels"}
' "$T/d.json" > "$T/post.json"
R=$(api -X POST --data-binary @"$T/post.json" "$G/api/dashboards/db")
echo "  $(echo "$R" | jq -r '"\(.status // .message) - version \(.version // "?") - \(.url // "")"')"
echo "Done. If the table is empty, wait for the first run (or check: kubectl -n $NS logs job/<k8s-cve job>)."

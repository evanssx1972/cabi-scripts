#!/usr/bin/env bash
# Freshservice (helpdesk tickets) is included when ~/.config/cabi/freshservice.env exists.
# Moves the WhatsUp Gold and UptimeRobot collectors from cron on kubernetes-master-01 into Kubernetes CronJobs.
#   ./install-collectors.sh          create/update Secret + ConfigMap + CronJobs, then run each once as a test
#   ./install-collectors.sh --update just refresh the scripts ConfigMap and the Secret (after editing a script or a key)
# The Secret is built from the existing ~/.config/cabi/*.env files, so nothing is retyped or written to disk.
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring; SRC="$HOME/.config/cabi"
for f in wug.env uptimerobot.env uptimerobot-operations.env veeam.env mssecurity.env faz.env ems.env tv1.env; do [ -s "$SRC/$f" ] || { echo "missing $SRC/$f"; exit 1; }; done
for f in wug-metrics.sh uptimerobot-metrics.sh veeam-metrics.sh ms-security-metrics.sh faz-metrics.sh faz-fct-metrics.sh ems-metrics.sh tv1-metrics.sh alert-digest.sh collectors-cronjobs.yaml; do [ -s "$f" ] || { echo "missing ./$f"; exit 1; }; done
sed -i 's/\r$//' wug-metrics.sh uptimerobot-metrics.sh veeam-metrics.sh ms-security-metrics.sh faz-metrics.sh faz-fct-metrics.sh ems-metrics.sh tv1-metrics.sh alert-digest.sh

echo "== Secret cabi-collector-creds"
kubectl -n $NS create secret generic cabi-collector-creds \
  --from-file=wug.env="$SRC/wug.env" \
  --from-file=uptimerobot.env="$SRC/uptimerobot.env" \
  --from-file=uptimerobot-operations.env="$SRC/uptimerobot-operations.env" \
  --from-file=veeam.env="$SRC/veeam.env" \
  --from-file=mssecurity.env="$SRC/mssecurity.env" \
  --from-file=faz.env="$SRC/faz.env" \
  --from-file=ems.env="$SRC/ems.env" \
  --from-file=tv1.env="$SRC/tv1.env" \
  $( [ -s "$SRC/freshservice.env" ] && printf -- '--from-file=freshservice.env=%s' "$SRC/freshservice.env" ) \
  --dry-run=client -o yaml | kubectl apply -f -
echo "== ConfigMap cabi-collector-scripts"
# Our scripts, plus extra files other collectors use (e.g. kev-collector) when they are in this folder.
FILES=(wug-metrics.sh uptimerobot-metrics.sh veeam-metrics.sh ms-security-metrics.sh faz-metrics.sh faz-fct-metrics.sh ems-metrics.sh tv1-metrics.sh alert-digest.sh)
for f in kev-metrics.sh kev-watchlist.txt freshservice-metrics.sh; do [ -s "$f" ] && { sed -i 's/\r$//' "$f"; FILES+=("$f"); } || true; done
ARGS=(); for f in "${FILES[@]}"; do ARGS+=("--from-file=$f"); done
# Keep any file already in the live ConfigMap that is not in this folder, so other collectors never lose their script.
LIVE=$(mktemp); trap 'rm -f "$LIVE"' EXIT
kubectl -n $NS get configmap cabi-collector-scripts -o json > "$LIVE" 2>/dev/null || echo '{"data":{}}' > "$LIVE"
kubectl -n $NS create configmap cabi-collector-scripts "${ARGS[@]}" --dry-run=client -o json \
  | jq --slurpfile live "$LIVE" '.data = (($live[0].data // {}) + .data)' \
  | kubectl apply -f -
echo "  files: $(kubectl -n $NS get configmap cabi-collector-scripts -o json | jq -r '.data | keys | join(" ")')"
[ "${1:-}" = "--update" ] && { echo "Updated. CronJobs pick it up on their next run."; exit 0; }

echo "== CronJobs"
kubectl apply -f collectors-cronjobs.yaml

echo "== Test run of each collector"
TESTS="wug-collector uptimerobot-main uptimerobot-operations veeam-collector ms-security-collector faz-collector forticlient-collector"
[ -s "$SRC/freshservice.env" ] && TESTS="$TESTS freshservice-collector"
for cj in $TESTS; do
  j="$cj-test-$(date +%H%M%S)"
  kubectl -n $NS create job "$j" --from=cronjob/$cj >/dev/null
  if kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=600s >/dev/null 2>&1; then
    echo "  $cj: OK"
  else
    echo "  $cj: FAILED - log:"; kubectl -n $NS logs "job/$j" --tail=20 | sed 's/^/    /'
  fi
  kubectl -n $NS logs "job/$j" 2>/dev/null | grep -i warning | sed 's/^/    /' || true
  kubectl -n $NS delete job "$j" --wait=false >/dev/null
done
echo
echo "Next: remove the old cron lines once the dashboards look right:"
echo "  crontab -l | grep -v -e wug-metrics -e uptimerobot-metrics | crontab -"

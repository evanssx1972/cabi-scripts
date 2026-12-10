#!/usr/bin/env bash
# Installs the work plan collector without touching the other collectors:
# adds workplan.env to Secret cabi-collector-creds and workplan-metrics.py to ConfigMap cabi-collector-scripts
# (merge patches - every other item stays as it is), applies the CronJob and its alerts, then runs it once.
#   ./install-workplan-collector.sh            install / update, then test
#   ./install-workplan-collector.sh --update   only refresh the script and settings
# Needs ~/.config/cabi/workplan.env (WORKPLAN_TASKS_URL / WORKPLAN_CAPACITY_URL - read-only SAS links).
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring; ENV="$HOME/.config/cabi/workplan.env"
[ -s "$ENV" ] || { echo "missing $ENV"; exit 1; }
for f in workplan-metrics.py workplan-collector.yaml workplan-alerts.yaml; do [ -s "$f" ] || { echo "missing ./$f"; exit 1; }; done
sed -i 's/\r$//' workplan-metrics.py "$ENV"
python3 workplan-metrics.py --dry-run > /tmp/workplan-test.$$ 2>&1 || true
grep -q '^workplan_up 1' /tmp/workplan-test.$$ && echo "Local test: OK ($(grep -c '^workplan_tasks{' /tmp/workplan-test.$$) task series)" \
  || { echo "Local test failed:"; head -5 /tmp/workplan-test.$$; rm -f /tmp/workplan-test.$$; exit 1; }
rm -f /tmp/workplan-test.$$

echo "== Secret cabi-collector-creds: add/replace item workplan.env"
kubectl -n $NS patch secret cabi-collector-creds --type merge \
  -p "$(jq -n --arg v "$(base64 -w0 "$ENV")" '{data: {"workplan.env": $v}}')" >/dev/null
echo "== ConfigMap cabi-collector-scripts: add/replace item workplan-metrics.py"
kubectl -n $NS patch configmap cabi-collector-scripts --type merge \
  -p "$(jq -n --rawfile v workplan-metrics.py '{data: {"workplan-metrics.py": $v}}')" >/dev/null
[ "${1:-}" = "--update" ] && { echo "Updated. The CronJob picks it up on its next run."; exit 0; }

echo "== CronJob and alerts"
kubectl apply -f workplan-collector.yaml -f workplan-alerts.yaml
j="workplan-collector-test-$(date +%H%M%S)"
kubectl -n $NS create job "$j" --from=cronjob/workplan-collector >/dev/null
if kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=300s >/dev/null 2>&1; then echo "  test run: OK"
else echo "  test run: FAILED - log:"; kubectl -n $NS logs "job/$j" --tail=20 | sed 's/^/    /'; fi
kubectl -n $NS logs "job/$j" 2>/dev/null | grep -i warning | sed 's/^/    /' || true
kubectl -n $NS delete job "$j" --wait=false >/dev/null

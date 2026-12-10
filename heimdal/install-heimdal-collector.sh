#!/usr/bin/env bash
# Installs / updates the Heimdal patching collector on kubernetes-master-01.
#   ~/scripts/install-heimdal-collector.sh             create Secret + ConfigMap + CronJob, then run once
#   ~/scripts/install-heimdal-collector.sh --discover  run once in --discover mode (counts + the field names Heimdal returns, nothing pushed)
# Needs heimdal-metrics.py and heimdal-collector.yaml next to this script, and ~/.config/cabi/heimdal.env (the same file the server collector uses).
set -euo pipefail
D="${CABI_ENV_DIR:-$HOME/.config/cabi}"; HERE="$(cd "$(dirname "$0")" && pwd)"; NS=monitoring
[ -s "$D/heimdal.env" ] || { echo "Missing $D/heimdal.env (HEIMDAL_API_KEY, HEIMDAL_CUSTOMER_ID)"; exit 1; }
kubectl -n $NS create secret generic heimdal-collector-creds --from-file=heimdal.env="$D/heimdal.env" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap heimdal-collector-script --from-file=heimdal-metrics.py="$HERE/heimdal-metrics.py" --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$HERE/heimdal-collector.yaml"
JOB=heimdal-manual-$(date +%H%M%S)
if [ "${1:-}" = "--discover" ]; then
  kubectl -n $NS create job --from=cronjob/heimdal-collector "$JOB" --dry-run=client -o json \
    | jq '.spec.template.spec.containers[0].command += ["--discover"]' | kubectl apply -f -
else
  kubectl -n $NS create job --from=cronjob/heimdal-collector "$JOB"
fi
echo "Waiting for $JOB (up to 20 min) ..."
for i in $(seq 1 240); do
  S=$(kubectl -n $NS get job "$JOB" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null || true)
  case "$S" in 1/*) echo "  finished OK"; break;; */1) echo "  JOB FAILED - log below"; break;; esac
  sleep 5
done
kubectl -n $NS logs job/"$JOB"

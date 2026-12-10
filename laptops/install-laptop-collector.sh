#!/usr/bin/env bash
# Installs / updates the laptop estate collector on kubernetes-master-01.
#   ~/scripts/install-laptop-collector.sh            create Secret + ConfigMap + CronJob, then run once
#   ~/scripts/install-laptop-collector.sh --update   after editing laptop-estate.py or an .env file
#   ~/scripts/install-laptop-collector.sh --discover run the collector once in --discover mode (shows each source's field names)
# Env files are read from ~/.config/cabi (same place as the other collectors). Existing ones are reused:
#   ems.env  tv1.env  mssecurity.env  heimdal.env  (already there)
#   ad.env  pdq.env  xensam.env  freshservice.env  (new - see *.env.example)
#   dell.env  lenovo.env  laptops.env              (optional)
set -euo pipefail
D="${CABI_ENV_DIR:-$HOME/.config/cabi}"; HERE="$(cd "$(dirname "$0")" && pwd)"; NS=monitoring
ARGS=()
for f in laptops.env ad.env pdq.env xensam.env ems.env tv1.env heimdal.env mssecurity.env freshservice.env dell.env lenovo.env pdq-warranty.csv xensam-computers.csv xensam-computers.xlsx; do
  if [ -s "$D/$f" ]; then ARGS+=(--from-file="$f=$D/$f"); echo "  using $f"; else echo "  (no $f - that source will be skipped)"; fi
done
kubectl -n $NS create secret generic laptop-collector-creds "${ARGS[@]}" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap laptop-collector-script --from-file=laptop-estate.py="$HERE/laptop-estate.py" --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$HERE/laptop-collector.yaml"
JOB=laptop-manual-$(date +%H%M%S)
if [ "${1:-}" = "--discover" ]; then
  kubectl -n $NS create job --from=cronjob/laptop-collector "$JOB" --dry-run=client -o json \
    | jq '.spec.template.spec.containers[0].command[2] |= sub("laptop-estate.py$"; "laptop-estate.py --discover")' | kubectl apply -f -
else
  kubectl -n $NS create job --from=cronjob/laptop-collector "$JOB"
fi
echo "Waiting for $JOB (up to 15 min) ..."
for i in $(seq 1 180); do
  S=$(kubectl -n $NS get job "$JOB" -o jsonpath='{.status.succeeded}/{.status.failed}' 2>/dev/null || true)
  case "$S" in 1/*) echo "  finished OK"; break;; */1) echo "  JOB FAILED - log below"; break;; esac
  sleep 5
done
kubectl -n $NS logs job/"$JOB"

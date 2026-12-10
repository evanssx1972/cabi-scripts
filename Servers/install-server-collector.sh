#!/usr/bin/env bash
# Installs / updates the server estate collector on kubernetes-master-01.
#   ~/scripts/install-server-collector.sh             create Secret + ConfigMap + CronJob, then run once
#   ~/scripts/install-server-collector.sh --discover  run once in --discover mode (record counts + field names per source)
# Needs laptop-estate.py and server-estate.py in the same folder as this script. Env files from ~/.config/cabi:
#   reused: ad.env pdq.env xensam.env (+ xensam-computers.csv) tv1.env mssecurity.env laptops.env
#   new:    heimdal.env  hyperv.env  linux-hosts.txt  servers.env (optional)  azure.env (optional - else mssecurity.env)
set -euo pipefail
D="${CABI_ENV_DIR:-$HOME/.config/cabi}"; HERE="$(cd "$(dirname "$0")" && pwd)"; NS=monitoring
ARGS=()
for f in servers.env laptops.env ad.env pdq.env xensam.env xensam-computers.csv tv1.env mssecurity.env azure.env heimdal.env hyperv.env linux-hosts.txt pdq-warranty.csv xensam-computers.xlsx; do
  if [ -s "$D/$f" ]; then ARGS+=(--from-file="$f=$D/$f"); echo "  using $f"; else echo "  (no $f)"; fi
done
kubectl -n $NS create secret generic server-collector-creds "${ARGS[@]}" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap server-collector-script --from-file=server-estate.py="$HERE/server-estate.py" \
  --from-file=laptop-estate.py="$HERE/laptop-estate.py" --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f "$HERE/server-collector.yaml"
JOB=server-manual-$(date +%H%M%S)
if [ "${1:-}" = "--discover" ]; then
  kubectl -n $NS create job --from=cronjob/server-collector "$JOB" --dry-run=client -o json \
    | jq '.spec.template.spec.containers[0].command[2] |= sub("server-estate.py$"; "server-estate.py --discover")' | kubectl apply -f -
else
  kubectl -n $NS create job --from=cronjob/server-collector "$JOB"
fi
echo "Waiting for $JOB ..."; kubectl -n $NS wait --for=condition=complete --timeout=20m job/"$JOB" || true
kubectl -n $NS logs job/"$JOB"

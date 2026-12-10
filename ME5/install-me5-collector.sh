#!/usr/bin/env bash
# Installs/updates the PowerVault ME5 collector. Run on kubernetes-master-01 from a folder holding:
#   me5-metrics.sh  me5-collector.yaml  me5-alerts.yaml  add-me5-to-vmware.py  me5-panels.json
# Creds: ~/.config/cabi/me5.env (ME5_URL=https://<mgmt IP>  ME5_USER=  ME5_PASS=  ME5_NAME=hq-me5)
#   ./install-me5-collector.sh            install, test run, add the storage section to the VMware dashboard
#   ./install-me5-collector.sh --update   refresh script + creds only
#   ./install-me5-collector.sh --debug    show the field names the array returns (if a panel stays empty)
set -euo pipefail
cd "$(dirname "$0")"; NS=monitoring; ENVF="$HOME/.config/cabi/me5.env"
[ -s "$ENVF" ] || { echo "missing $ENVF"; exit 1; }
sed -i 's/\r$//' me5-metrics.sh "$ENVF"
if [ "${1:-}" = "--debug" ]; then ENVF="$ENVF" PUSHGATEWAY_URL=http://127.0.0.1:1 bash me5-metrics.sh --debug; exit 0; fi
kubectl -n $NS create secret generic me5-collector-creds --from-file=me5.env="$ENVF" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap me5-collector-script --from-file=me5-metrics.sh --dry-run=client -o yaml | kubectl apply -f -
[ "${1:-}" = "--update" ] && { echo "Updated - used on the next run (within 5 minutes)."; exit 0; }
kubectl get sa -n $NS cabi-collector >/dev/null 2>&1 || kubectl -n $NS create sa cabi-collector
kubectl apply -f me5-collector.yaml -f me5-alerts.yaml
j="me5-test-$(date +%H%M%S)"; kubectl -n $NS create job "$j" --from=cronjob/me5-collector >/dev/null
kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=180s >/dev/null 2>&1 && echo "Test run OK:" || echo "Test run FAILED:"
kubectl -n $NS logs "job/$j" --tail=10 | sed 's/^/  /'
echo "== VMware dashboard"
python3 add-me5-to-vmware.py

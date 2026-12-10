#!/usr/bin/env bash
# Installs/updates the Dell Compellent SCv3020 collector. Run on kubernetes-master-01 from ~/me5 (needs:
#   sc-metrics.sh  sc-collector.yaml  sc-alerts.yaml  sc-panels.json  add-me5-to-vmware.py)
# Creds: ~/.config/cabi/sc.env (SC_URL=https://HQ-APP001.cabi.org:3033  SC_USER=svc-grafana  SC_PASS=...)
#   ./install-sc-collector.sh            install, test run, add the SCv3020 section to the VMware dashboard
#   ./install-sc-collector.sh --update   refresh script + creds only
#   ./install-sc-collector.sh --debug    run once here and print what it would push (nothing pushed)
set -euo pipefail
cd "$(dirname "$0")"; NS=monitoring; ENVF="$HOME/.config/cabi/sc.env"
[ -s "$ENVF" ] || { echo "missing $ENVF"; exit 1; }
sed -i 's/\r$//' sc-metrics.sh "$ENVF"
if [ "${1:-}" = "--debug" ]; then ENVF="$ENVF" bash sc-metrics.sh --debug; exit 0; fi
kubectl -n $NS create secret generic sc-collector-creds --from-file=sc.env="$ENVF" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap sc-collector-script --from-file=sc-metrics.sh --dry-run=client -o yaml | kubectl apply -f -
[ "${1:-}" = "--update" ] && { echo "Updated - used on the next run (within 5 minutes)."; exit 0; }
kubectl get sa -n $NS cabi-collector >/dev/null 2>&1 || kubectl -n $NS create sa cabi-collector
kubectl apply -f sc-collector.yaml -f sc-alerts.yaml
j="sc-test-$(date +%H%M%S)"; kubectl -n $NS create job "$j" --from=cronjob/sc-collector >/dev/null
kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=280s >/dev/null 2>&1 && echo "Test run OK:" || echo "Test run FAILED:"
kubectl -n $NS logs "job/$j" --tail=10 | sed 's/^/  /'
echo "== VMware dashboard"
python3 add-me5-to-vmware.py sc-panels.json 1001 1099

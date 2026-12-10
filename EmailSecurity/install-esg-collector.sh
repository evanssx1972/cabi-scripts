#!/usr/bin/env bash
# Installs/updates the Libraesva email security collector + alerts + dashboard. Run on kubernetes-master-01 from ~/esg, holding:
#   esg-metrics.py  esg-collector.yaml  esg-alerts.yaml  email-security-dashboard.json  import-dashboard.py
# Key: ~/.config/cabi/esg.env (ESG_URL, ESG_USER, ESG_KEY, ESG_SWITCH_USER) -> its own Secret esg-collector-creds.
#   ./install-esg-collector.sh            install, test run, import the dashboard
#   ./install-esg-collector.sh --update   refresh script + key only
#   ./install-esg-collector.sh --debug    run once here and print what would be pushed
set -euo pipefail
cd "$(dirname "$0")"; NS=monitoring; ENVF="$HOME/.config/cabi/esg.env"
[ -s "$ENVF" ] || { echo "missing $ENVF"; exit 1; }
sed -i 's/\r$//' esg-metrics.py "$ENVF"
if [ "${1:-}" = "--debug" ]; then ENVF="$ENVF" PUSHGATEWAY_URL=none python3 esg-metrics.py --debug; exit 0; fi
kubectl -n $NS create secret generic esg-collector-creds --from-file=esg.env="$ENVF" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap esg-collector-script --from-file=esg-metrics.py --dry-run=client -o yaml | kubectl apply -f -
[ "${1:-}" = "--update" ] && { echo "Updated - used on the next run (within 15 minutes)."; exit 0; }
kubectl get sa -n $NS cabi-collector >/dev/null 2>&1 || kubectl -n $NS create sa cabi-collector
kubectl apply -f esg-collector.yaml -f esg-alerts.yaml
j="esg-test-$(date +%H%M%S)"; kubectl -n $NS create job "$j" --from=cronjob/esg-collector >/dev/null
kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=580s >/dev/null 2>&1 && echo "Test run OK:" || echo "Test run FAILED:"
kubectl -n $NS logs "job/$j" --tail=10 | sed 's/^/  /'
echo "== Dashboard"
python3 import-dashboard.py email-security-dashboard.json "Security"

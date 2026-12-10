#!/usr/bin/env bash
# Installs/updates the FortiGate + FortiSwitch collector (HQ, Silwood, ...). Run on kubernetes-master-01 from ~/fortigate, holding:
#   fortigate-metrics.py  fortigate-collector.yaml  fortigate-alerts.yaml  network-hq-dashboard.json  import-dashboard.py
# Keys: ~/.config/cabi/fortigate.env   FG_URL / FG_TOKEN = HQ;  FG_SILWOOD_URL / FG_SILWOOD_TOKEN = Silwood (add FG_<NAME>_URL/_TOKEN for more sites)
#   ./install-fortigate-collector.sh            install, test run, import the "Network - HQ" dashboard
#   ./install-fortigate-collector.sh --update   refresh script + key only
#   ./install-fortigate-collector.sh --debug    run once here and print what would be pushed (nothing pushed)
set -euo pipefail
cd "$(dirname "$0")"; NS=monitoring; ENVF="$HOME/.config/cabi/fortigate.env"
[ -s "$ENVF" ] || { echo "missing $ENVF"; exit 1; }
sed -i 's/\r$//' fortigate-metrics.py "$ENVF"
if [ "${1:-}" = "--debug" ]; then ENVF="$ENVF" PUSHGATEWAY_URL=none python3 fortigate-metrics.py --debug; exit 0; fi
kubectl -n $NS create secret generic fortigate-collector-creds --from-file=fortigate.env="$ENVF" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap fortigate-collector-script --from-file=fortigate-metrics.py --dry-run=client -o yaml | kubectl apply -f -
[ "${1:-}" = "--update" ] && { echo "Updated - used on the next run (within 5 minutes)."; exit 0; }
kubectl get sa -n $NS cabi-collector >/dev/null 2>&1 || kubectl -n $NS create sa cabi-collector
kubectl apply -f fortigate-collector.yaml -f fortigate-alerts.yaml
j="fortigate-test-$(date +%H%M%S)"; kubectl -n $NS create job "$j" --from=cronjob/fortigate-collector >/dev/null
kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=200s >/dev/null 2>&1 && echo "Test run OK:" || echo "Test run FAILED:"
kubectl -n $NS logs "job/$j" --tail=10 | sed 's/^/  /'
echo "== Dashboard"
python3 import-dashboard.py network-hq-dashboard.json "Infrastructure"

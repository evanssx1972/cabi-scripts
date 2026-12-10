#!/usr/bin/env bash
# Installs/updates the failed-logins collector + alerts + dashboard. Run on kubernetes-master-01 from ~/logins, holding:
#   login-metrics.py  login-collector.yaml  login-alerts.yaml  failed-logins-dashboard.json  import-dashboard.py
# Uses copies of the existing keys ~/.config/cabi/mssecurity.env and faz.env in its OWN Secret (login-collector-creds).
#   ./install-login-collector.sh            install, test run, import the dashboard
#   ./install-login-collector.sh --update   refresh script + keys only
set -euo pipefail
cd "$(dirname "$0")"; NS=monitoring; SRC="$HOME/.config/cabi"
for f in mssecurity.env faz.env; do [ -s "$SRC/$f" ] || { echo "missing $SRC/$f"; exit 1; }; done
sed -i 's/\r$//' login-metrics.py
kubectl -n $NS create secret generic login-collector-creds --from-file=mssecurity.env="$SRC/mssecurity.env" --from-file=faz.env="$SRC/faz.env" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap login-collector-script --from-file=login-metrics.py --dry-run=client -o yaml | kubectl apply -f -
[ "${1:-}" = "--update" ] && { echo "Updated - used on the next run (within 15 minutes)."; exit 0; }
kubectl get sa -n $NS cabi-collector >/dev/null 2>&1 || kubectl -n $NS create sa cabi-collector
kubectl apply -f login-collector.yaml -f login-alerts.yaml
j="login-test-$(date +%H%M%S)"; kubectl -n $NS create job "$j" --from=cronjob/login-collector >/dev/null
echo "Test run (FortiAnalyzer searches take a minute or two)..."
kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=580s >/dev/null 2>&1 && echo "Test run OK:" || echo "Test run FAILED:"
kubectl -n $NS logs "job/$j" --tail=15 | sed 's/^/  /'
echo "== Dashboard"
python3 import-dashboard.py failed-logins-dashboard.json "Security"

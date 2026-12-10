#!/usr/bin/env bash
# Installs/updates the Nessus collector. Run on kubernetes-master-01 from a folder holding:
#   nessus-metrics.py  nessus-collector.yaml  nessus-alerts.yaml
# Keys are read from ~/.config/cabi/nessus.env (create it first - see README step 2). Nothing is printed.
#   ./install-nessus-collector.sh            install + test run
#   ./install-nessus-collector.sh --update   refresh script + keys only
set -euo pipefail
cd "$(dirname "$0")"; NS=monitoring; ENVF="$HOME/.config/cabi/nessus.env"
[ -s "$ENVF" ] || { echo "missing $ENVF"; exit 1; }
for f in nessus-metrics.py nessus-collector.yaml nessus-alerts.yaml; do [ -s "$f" ] || { echo "missing ./$f"; exit 1; }; done
sed -i 's/\r$//' nessus-metrics.py "$ENVF"
kubectl -n $NS create secret generic nessus-collector-creds --from-env-file="$ENVF" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap nessus-collector-script --from-file=nessus-metrics.py --dry-run=client -o yaml | kubectl apply -f -
[ "${1:-}" = "--update" ] && { echo "Updated - used on the next run."; exit 0; }
kubectl get sa -n $NS cabi-collector >/dev/null 2>&1 || kubectl -n $NS create sa cabi-collector
kubectl apply -f nessus-collector.yaml -f nessus-alerts.yaml
j="nessus-test-$(date +%H%M%S)"; kubectl -n $NS create job "$j" --from=cronjob/nessus-collector >/dev/null
echo "Test run $j (big scans can take a few minutes)..."
if kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=900s >/dev/null 2>&1; then echo "OK:"; else echo "FAILED:"; fi
kubectl -n $NS logs "job/$j" --tail=30 | sed 's/^/  /'

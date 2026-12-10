#!/usr/bin/env bash
# Installs/updates the security-extras collector. Run on kubernetes-master-01 from ~/secextra holding:
#   secextra-metrics.py  secextra-collector.yaml  secextra-alerts.yaml
# Uses copies of ~/.config/cabi/mssecurity.env and faz.env (the same app / API key as the Microsoft Security and login collectors).
#   ./install-secextra-collector.sh --test     run once here, print what it finds (nothing pushed)
#   ./install-secextra-collector.sh            install, test run in the cluster
#   ./install-secextra-collector.sh --update   refresh script + keys only
set -euo pipefail
cd "$(dirname "$0")"; NS=monitoring; SRC="$HOME/.config/cabi"
for f in mssecurity.env faz.env; do [ -s "$SRC/$f" ] || { echo "missing $SRC/$f"; exit 1; }; done
sed -i 's/\r$//' secextra-metrics.py
if [ "${1:-}" = "--test" ]; then
  TMPC=$(mktemp -d); trap 'rm -rf "$TMPC"' EXIT; cp "$SRC/mssecurity.env" "$SRC/faz.env" "$TMPC/"
  CRED_DIR="$TMPC" TZ=Europe/London python3 secextra-metrics.py --debug 2>&1 | grep -v '_role_member{\|_admin_without_mfa{' | head -70; exit 0
fi
kubectl -n $NS create secret generic secextra-collector-creds --from-file=mssecurity.env="$SRC/mssecurity.env" --from-file=faz.env="$SRC/faz.env" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap secextra-collector-script --from-file=secextra-metrics.py --dry-run=client -o yaml | kubectl apply -f -
[ "${1:-}" = "--update" ] && { echo "Updated - used on the next run (within the hour)."; exit 0; }
kubectl get sa -n $NS cabi-collector >/dev/null 2>&1 || kubectl -n $NS create sa cabi-collector
kubectl apply -f secextra-collector.yaml -f secextra-alerts.yaml
j="secextra-test-$(date +%H%M%S)"; kubectl -n $NS create job "$j" --from=cronjob/secextra-collector >/dev/null
echo "Test run (the FortiAnalyzer search takes a minute or two)..."
kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=880s >/dev/null 2>&1 && echo "Test run OK:" || echo "Test run FAILED:"
kubectl -n $NS logs "job/$j" --tail=15 | sed 's/^/  /'

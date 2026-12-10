#!/usr/bin/env bash
# Installs/updates the PowerDMARC collector. Run on kubernetes-master-01 from ~/powerdmarc holding:
#   powerdmarc-metrics.py  powerdmarc-collector.yaml  powerdmarc-alerts.yaml
#   ./install-powerdmarc-collector.sh            first time: uses (or asks for) the token, test-runs, installs
#   ./install-powerdmarc-collector.sh --test     run once here and show what would be pushed (nothing pushed)
#   ./install-powerdmarc-collector.sh --update   refresh the script only
#   ./install-powerdmarc-collector.sh --token    replace the token
# The token is a PowerDMARC Personal Access Token with READ permissions (domains, reports, audit logs).
set -euo pipefail
cd "$(dirname "$0")"; NS=monitoring; ENVF="$HOME/.config/cabi/powerdmarc.env"
mkdir -p "$(dirname "$ENVF")"; sed -i 's/\r$//' powerdmarc-metrics.py powerdmarc-collector.yaml powerdmarc-alerts.yaml
if [ ! -s "$ENVF" ] || [ "${1:-}" = "--token" ]; then
  read -rsp "PowerDMARC Personal Access Token (input hidden): " k; echo
  ( umask 077; printf 'POWERDMARC_TOKEN=%s\n' "$k" > "$ENVF" ); echo "Saved to $ENVF (only readable by you)"
fi
if [ "${1:-}" = "--test" ]; then ENVF="$ENVF" PUSHGATEWAY_URL=none python3 powerdmarc-metrics.py --debug; exit 0; fi
echo "== Checking the token works from here (about a minute - PowerDMARC asks for 2s between calls)"
ENVF="$ENVF" PUSHGATEWAY_URL=none python3 powerdmarc-metrics.py --debug >/dev/null
kubectl -n $NS create secret generic powerdmarc-collector-creds --from-file=powerdmarc.env="$ENVF" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap powerdmarc-collector-script --from-file=powerdmarc-metrics.py --dry-run=client -o yaml | kubectl apply -f -
[ "${1:-}" = "--update" ] || [ "${1:-}" = "--token" ] && { echo "Updated - used on the next run (hourly, at :37)."; exit 0; }
kubectl get sa -n $NS cabi-collector >/dev/null 2>&1 || kubectl -n $NS create sa cabi-collector
kubectl apply -f powerdmarc-collector.yaml -f powerdmarc-alerts.yaml
j="powerdmarc-test-$(date +%H%M%S)"; kubectl -n $NS create job "$j" --from=cronjob/powerdmarc-collector >/dev/null
kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=600s >/dev/null 2>&1 && echo "Test run OK:" || echo "Test run FAILED:"
kubectl -n $NS logs "job/$j" --tail=10 | sed 's/^/  /'

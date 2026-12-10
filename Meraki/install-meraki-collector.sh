#!/usr/bin/env bash
# Installs/updates the Cisco Meraki collector. Run on kubernetes-master-01 from ~/meraki holding:
#   meraki-metrics.py  meraki-collector.yaml  meraki-alerts.yaml
#   ./install-meraki-collector.sh            first time: asks for the API key, test-runs, installs
#   ./install-meraki-collector.sh --orgs     list the organisations and networks (sites) the key can see
#   ./install-meraki-collector.sh --test     run once here and show what would be pushed (nothing pushed)
#   ./install-meraki-collector.sh --update   refresh the script only
#   ./install-meraki-collector.sh --token    replace the API key
# The key should belong to a dedicated Meraki dashboard admin with READ-ONLY organisation access.
set -euo pipefail
cd "$(dirname "$0")"; NS=monitoring; ENVF="$HOME/.config/cabi/meraki.env"
mkdir -p "$(dirname "$ENVF")"; sed -i 's/\r$//' meraki-metrics.py meraki-collector.yaml meraki-alerts.yaml
if [ ! -s "$ENVF" ] || [ "${1:-}" = "--token" ]; then
  [ -s "$ENVF" ] && . "$ENVF"
  read -rsp "Meraki API key (input hidden): " k; echo
  read -rp "Organisation ID (blank = every org the key can see) [${MERAKI_ORG_ID:-}]: " o; o="${o:-${MERAKI_ORG_ID:-}}"
  ( umask 077; printf 'MERAKI_API_KEY=%s\n' "$k" > "$ENVF"; [ -n "$o" ] && printf 'MERAKI_ORG_ID=%s\n' "$o" >> "$ENVF"; true )
  echo "Saved to $ENVF (only readable by you)"
fi
case "${1:-}" in
  --orgs) ENVF="$ENVF" python3 meraki-metrics.py --orgs; exit 0;;
  --test) ENVF="$ENVF" PUSHGATEWAY_URL=none python3 meraki-metrics.py --debug | head -80; exit 0;;
esac
echo "== Checking the key works from here"
ENVF="$ENVF" PUSHGATEWAY_URL=none python3 meraki-metrics.py --debug >/dev/null
kubectl -n $NS create secret generic meraki-collector-creds --from-file=meraki.env="$ENVF" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap meraki-collector-script --from-file=meraki-metrics.py --dry-run=client -o yaml | kubectl apply -f -
[ "${1:-}" = "--update" ] || [ "${1:-}" = "--token" ] && { echo "Updated - used on the next run (within 5 minutes)."; exit 0; }
kubectl get sa -n $NS cabi-collector >/dev/null 2>&1 || kubectl -n $NS create sa cabi-collector
kubectl apply -f meraki-collector.yaml -f meraki-alerts.yaml
j="meraki-test-$(date +%H%M%S)"; kubectl -n $NS create job "$j" --from=cronjob/meraki-collector >/dev/null
kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=230s >/dev/null 2>&1 && echo "Test run OK:" || echo "Test run FAILED:"
kubectl -n $NS logs "job/$j" --tail=10 | sed 's/^/  /'
echo "Next: cd ~/hubs && python3 worldmap.py --check   (shows which Meraki MX each site matched)"

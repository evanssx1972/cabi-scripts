#!/usr/bin/env bash
# Installs/updates the iOmart VCD collector. Run on kubernetes-master-01 from ~/vcd holding:
#   vcd-metrics.py  vcd-collector.yaml  vcd-alerts.yaml  vcd-dashboard.json
#   ./install-vcd-collector.sh            first time: asks for the VCD address, org and API token, test-runs, installs
#   ./install-vcd-collector.sh --test     run once here and show what would be pushed (nothing pushed)
#   ./install-vcd-collector.sh --fields   run once here and list the fields VCD returns
#   ./install-vcd-collector.sh --update   refresh the script (and key) only
#   ./install-vcd-collector.sh --token    replace the API token
set -euo pipefail
cd "$(dirname "$0")"; NS=monitoring; ENVF="$HOME/.config/cabi/vcd.env"
mkdir -p "$(dirname "$ENVF")"; sed -i 's/\r$//' vcd-metrics.py
if [ ! -s "$ENVF" ] || [ "${1:-}" = "--token" ]; then
  [ -s "$ENVF" ] && . "$ENVF"
  read -rp "VCD portal address [${VCD_URL:-https://...}]: " u; VCD_URL="${u:-${VCD_URL:-}}"
  read -rp "Organisation name (as in the portal URL /tenant/<org>) [${VCD_ORG:-}]: " o; VCD_ORG="${o:-${VCD_ORG:-}}"
  read -rsp "API access token (input hidden): " t; echo
  ( umask 077; printf 'VCD_URL=%s\nVCD_ORG=%s\nVCD_TOKEN=%s\n' "${VCD_URL%/}" "$VCD_ORG" "$t" > "$ENVF" )
  echo "Saved to $ENVF (only readable by you)"
fi
case "${1:-}" in
  --test)   ENVF="$ENVF" PUSHGATEWAY_URL=none python3 vcd-metrics.py --debug | head -80; exit 0;;
  --fields) ENVF="$ENVF" PUSHGATEWAY_URL=none python3 vcd-metrics.py --fields; exit 0;;
esac
echo "== Checking the token works from here"
ENVF="$ENVF" PUSHGATEWAY_URL=none python3 vcd-metrics.py --debug >/dev/null
kubectl -n $NS create secret generic vcd-collector-creds --from-file=vcd.env="$ENVF" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap vcd-collector-script --from-file=vcd-metrics.py --dry-run=client -o yaml | kubectl apply -f -
[ "${1:-}" = "--update" ] || [ "${1:-}" = "--token" ] && { echo "Updated - used on the next run (within 5 minutes)."; exit 0; }
kubectl get sa -n $NS cabi-collector >/dev/null 2>&1 || kubectl -n $NS create sa cabi-collector
kubectl apply -f vcd-collector.yaml -f vcd-alerts.yaml
j="vcd-test-$(date +%H%M%S)"; kubectl -n $NS create job "$j" --from=cronjob/vcd-collector >/dev/null
kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=230s >/dev/null 2>&1 && echo "Test run OK:" || echo "Test run FAILED:"
kubectl -n $NS logs "job/$j" --tail=10 | sed 's/^/  /'
echo "== Dashboard"
~/scripts/import-dashboard.sh vcd-dashboard.json "4. Servers, network & backups"

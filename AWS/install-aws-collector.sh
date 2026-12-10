#!/usr/bin/env bash
# Installs/updates the AWS collector + alerts, and adds the AWS sections to the Backups (cabi-backups) and Server Estate (cabi-servers)
# dashboards. Run on kubernetes-master-01 from ~/aws, holding: aws-metrics.sh aws-collector.yaml aws-alerts.yaml add-panels.py
#   aws-backup-panels.json aws-server-panels.json      Key: ~/.config/cabi/aws.env -> its own Secret aws-collector-creds.
#   ./install-aws-collector.sh            install, test run, add the dashboard sections
#   ./install-aws-collector.sh --update   refresh script + key only
set -euo pipefail
cd "$(dirname "$0")"; NS=monitoring; ENVF="$HOME/.config/cabi/aws.env"
[ -s "$ENVF" ] || { echo "missing $ENVF"; exit 1; }
sed -i 's/\r$//' aws-metrics.sh "$ENVF"
kubectl -n $NS create secret generic aws-collector-creds --from-file=aws.env="$ENVF" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n $NS create configmap aws-collector-script --from-file=aws-metrics.sh --dry-run=client -o yaml | kubectl apply -f -
[ "${1:-}" = "--update" ] && { echo "Updated - used on the next run (within 15 minutes)."; exit 0; }
kubectl get sa -n $NS cabi-collector >/dev/null 2>&1 || kubectl -n $NS create sa cabi-collector
kubectl apply -f aws-collector.yaml -f aws-alerts.yaml
j="aws-test-$(date +%H%M%S)"; kubectl -n $NS create job "$j" --from=cronjob/aws-collector >/dev/null
echo "Test run (installs the AWS CLI in the pod first - about a minute)..."
kubectl -n $NS wait --for=condition=complete "job/$j" --timeout=580s >/dev/null 2>&1 && echo "Test run OK:" || echo "Test run FAILED:"
kubectl -n $NS logs "job/$j" --tail=10 | sed 's/^/  /'
echo "== Dashboards"
python3 add-panels.py cabi-backups aws-backup-panels.json 1201 1220
python3 add-panels.py cabi-servers aws-server-panels.json 1301 1310 || echo "  (Server Estate dashboard cabi-servers not found - import it first, then re-run this script)"

#!/usr/bin/env bash
# NIST CSF 2.0 profile - install or update everything. Run on kubernetes-master-01 as its, from the folder holding the NIST files.
#   ./install-nist.sh            ConfigMaps + CronJob + rules, run the collector once, import the source dashboard to Archive
#   ./install-nist.sh --csv      only reload nist-attestations.csv and run the collector (after editing the CSV)
# Then republish the SOC hub (see the end of this script).
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring

kubectl -n $NS create configmap nist-attestations --from-file=nist-attestations.csv --dry-run=client -o yaml | kubectl apply -f -
if [[ "${1:-}" != "--csv" ]]; then
  kubectl -n $NS create configmap nist-collector-script --from-file=nist-metrics.py --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -f nist-collector.yaml
  kubectl apply -f nist-rules.yaml
fi

# run the collector now (ConfigMap updates take up to a minute to reach a new pod, so wait first)
sleep 60
J=nist-now-$(date +%s)
kubectl -n $NS create job --from=cronjob/nist-collector "$J"
kubectl -n $NS wait --for=condition=complete "job/$J" --timeout=120s && kubectl -n $NS logs "job/$J"

if [[ "${1:-}" != "--csv" ]]; then
  set -a; source ~/.config/cabi/grafana.env; set +a
  ~/scripts/import-dashboard.sh nist-csf-dashboard.json "Archive"
fi

cat <<'EOF'

Done. Now republish the SOC hub so the NIST CSF tab picks up the latest source:
  cd ~/hubs; set -a; source ~/.config/cabi/grafana.env; set +a
  kubectl -n monitoring port-forward svc/grafana 3000:80 >/dev/null 2>&1 & sleep 3
  export GRAFANA_URL=http://127.0.0.1:3000
  python3 publish_hubs.py soc --snapshot && python3 publish_hubs.py soc && python3 publish_hubs.py soc --apply
  kill %1; git add -A && git commit -qm "SOC: NIST CSF tab"
EOF

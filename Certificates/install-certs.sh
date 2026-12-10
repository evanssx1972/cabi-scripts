#!/usr/bin/env bash
# Website certificates - install or update everything. Run on kubernetes-master-01 as its, from the folder holding the cert files.
#   ./install-certs.sh             ConfigMaps + CronJobs + alert rules, run both collectors once, import the source dashboard to Archive
#   ./install-certs.sh --targets   only reload cert-targets.csv and re-run the collectors (after re-running build_cert_targets.py)
# Then add the tab to the NOC hub (first time) and republish it - see the end of this script.
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring

kubectl -n $NS create configmap cert-targets --from-file=cert-targets.csv --dry-run=client -o yaml | kubectl apply -f -
if [[ "${1:-}" != "--targets" ]]; then
  kubectl -n $NS create configmap cert-collector-script --from-file=cert-metrics.py --dry-run=client -o yaml | kubectl apply -f -
  kubectl apply -f cert-collector.yaml
  kubectl apply -f certs-alerts.yaml
fi

# run both collectors now (ConfigMap updates take up to a minute to reach a new pod, so wait first)
sleep 60
T=$(date +%s)
kubectl -n $NS create job --from=cronjob/cert-collector "cert-now-$T"
kubectl -n $NS create job --from=cronjob/cert-domains-collector "cert-domains-now-$T"
kubectl -n $NS wait --for=condition=complete "job/cert-now-$T" --timeout=300s && kubectl -n $NS logs "job/cert-now-$T" | tail -40
kubectl -n $NS wait --for=condition=complete "job/cert-domains-now-$T" --timeout=600s && kubectl -n $NS logs "job/cert-domains-now-$T" | tail -20

if [[ "${1:-}" != "--targets" ]]; then
  set -a; source ~/.config/cabi/grafana.env; set +a
  ~/scripts/import-dashboard.sh certificates-dashboard.json "Archive"
fi

cat <<'EOF'

Done. First time only - add the tab to the NOC hub: in ~/hubs/hubs/noc.py add
    HUB.tab_from("Certificates", "cabi-certificates", names={"cabi-certificates": "Certificates"})
Then (every time) refresh the snapshot and republish the NOC hub:
  cd ~/hubs; set -a; source ~/.config/cabi/grafana.env; set +a
  kubectl -n monitoring port-forward svc/grafana 3000:80 >/dev/null 2>&1 & sleep 3
  export GRAFANA_URL=http://127.0.0.1:3000
  python3 publish_hubs.py noc --snapshot && python3 publish_hubs.py noc && python3 publish_hubs.py noc --apply
  kill %1; git add -A && git commit -qm "NOC: Certificates tab"
EOF

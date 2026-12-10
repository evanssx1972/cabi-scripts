#!/usr/bin/env bash
# Infrastructure monitoring (replaces WhatsUp Gold) - install or update. Run on kubernetes-master-01 as its, from ~/infra.
#   ./install-infra.sh             everything: blackbox exporter, probes, recording rules, dashboard (alerts stay OFF)
#   ./install-infra.sh --test      only ping each site gateway from the cluster (checks the firewall/VPN rules)
#   ./install-infra.sh --targets   after editing infra-devices.csv: regenerate and reload the probes and rules
#   ./install-infra.sh --agents    list the machines that should have a monitoring agent but are not reporting
#   ./install-infra.sh --alerts    switch the alerts on (after the parallel run with WhatsUp Gold looks right)
set -euo pipefail
export LC_ALL=C
cd "$(dirname "$0")"
NS=monitoring
MODE="${1:-all}"
QUERY_URL="https://internal-grafana.cabi.org/api/datasources/proxy/uid/PBFA97CFB590B2093/api/v1/query"

gateway_test() {
  echo "== Pinging each site gateway from the cluster (infra-blackbox pod)"
  python3 - <<'PY' > /tmp/infra-gateways.txt
import csv
rows = csv.DictReader(l for l in open("infra-devices.csv", encoding="utf-8-sig") if l.strip() and not l.startswith("#"))
for r in rows:
    if r.get("gateway", "").lower() == "yes" and r.get("address"): print(r["site"], r["address"], r["name"], sep="\t")
PY
  local bad=0
  while IFS=$'\t' read -r site addr name; do
    r=$(kubectl -n $NS exec deploy/infra-blackbox -- wget -qO- "http://localhost:9115/probe?module=icmp&target=$addr" 2>/dev/null \
        | awk '/^probe_success /{s=$2} /^probe_duration_seconds /{d=$2} END{printf "%s %.0f", s, d*1000}')
    ok=${r%% *}; ms=${r##* }
    if [[ "$ok" == "1" ]]; then printf "  OK    %-12s %-16s %4s ms  %s\n" "$site" "$addr" "$ms" "$name"
    else printf "  FAIL  %-12s %-16s         %s\n" "$site" "$addr" "$name"; bad=$((bad+1)); fi
  done < /tmp/infra-gateways.txt
  [[ $bad -eq 0 ]] && echo "  All site gateways answer." || echo "  $bad gateway(s) do not answer ping from the cluster: allow ICMP from 10.10.4.0/24 on the FortiGate / that site's MX, then re-run ./install-infra.sh --test"
}

case "$MODE" in
  --test) gateway_test; exit 0 ;;
  --agents)
    set -a; source ~/.config/cabi/grafana.env; set +a
    curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" "$QUERY_URL" --data-urlencode 'query=infra:agent_missing' \
      | jq -r '.data.result[] | "\(.metric.agent)\t\(.metric.site)\t\(.metric.device)"' | sort > /tmp/infra-agents.txt
    echo "Machines that should run a monitoring agent but are not reporting: $(wc -l < /tmp/infra-agents.txt)"
    column -t -s $'\t' /tmp/infra-agents.txt | sed 's/^/  /'
    awk -F'\t' '$1=="windows"{print $3}' /tmp/infra-agents.txt | sed -E 's/[ (].*//; s/\..*//' | tr a-z A-Z | sort -u > agents-missing-windows.txt
    echo "Windows names written to ~/infra/agents-missing-windows.txt - copy to the PC and run Deploy-WindowsExporter.ps1 -ComputerName (Get-Content .\agents-missing-windows.txt)"
    exit 0 ;;
  --alerts)
    kubectl apply -f infra-alerts.yaml
    echo "Alerts on (PrometheusRule cabi-infra-alerts). Check in Alertmanager / the NOC Alerts tab that nothing unexpected fires."
    exit 0 ;;
esac

echo "== Generating probes and rules from infra-devices.csv"
python3 build_infra_targets.py infra-devices.csv

if [[ "$MODE" == "all" ]]; then
  echo "== infra-blackbox exporter"
  out=$(kubectl apply -f infra-blackbox.yaml); echo "$out"
  # modules changed -> restart so the pod reads them (not needed on first install)
  if grep -q 'infra-blackbox-config configured' <<<"$out"; then kubectl -n $NS rollout restart deploy/infra-blackbox; fi
  kubectl -n $NS rollout status deploy/infra-blackbox --timeout=180s
  gateway_test
fi

echo "== Probes (ScrapeConfigs) and recording rules"
kubectl apply -f infra-targets.yaml
kubectl apply -f infra-linux-targets.yaml
kubectl apply -f infra-rules.yaml

if [[ "$MODE" == "all" ]]; then
  echo "== Dashboard (source dashboard cabi-infra -> Archive)"
  python3 build_infra_dashboard.py
  set -a; source ~/.config/cabi/grafana.env; set +a
  ~/scripts/import-dashboard.sh infra-dashboard.json "Archive"
fi

echo "== Waiting 2 minutes for the first results..."
sleep 120
set -a; source ~/.config/cabi/grafana.env; set +a
echo "Devices answering, per site (answering / in the list):"
curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" "$QUERY_URL" \
  --data-urlencode 'query=sum by (site) (infra:device_up) or (infra:site_devices * 0)' \
  | jq -r '.data.result[] | "\(.metric.site)\t\(.value[1])"' | sort > /tmp/infra-up.txt || true
curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" "$QUERY_URL" --data-urlencode 'query=infra:site_devices' \
  | jq -r '.data.result[] | "\(.metric.site)\t\(.value[1])"' | sort > /tmp/infra-all.txt || true
join -t $'\t' -a 2 /tmp/infra-up.txt /tmp/infra-all.txt | awk -F'\t' '{printf "  %-12s %3s / %s\n", $1, ($3==""?"0":$2), ($3==""?$2:$3)}'
echo "Not answering right now:"
curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" "$QUERY_URL" --data-urlencode 'query=infra:check_up == 0' \
  | jq -r '.data.result[] | "  \(.metric.site)\t\(.metric.device)\t\(.metric.check)\t\(.metric.instance)"' | sort | column -t -s $'\t' | head -60

if [[ "$MODE" == "all" ]]; then
cat <<'EOF'

Done. Alerts are still OFF - WhatsUp Gold keeps alerting during the parallel run. Switch them on later with: ./install-infra.sh --alerts

First time only - add the tab to the NOC hub. In ~/hubs/hubs/noc.py add:
    HUB.tab_from("Infrastructure", "cabi-infra", names={"cabi-infra": "Infrastructure"})
and in ~/hubs/hubs/alert_areas.py add "Infra" to the Network pattern, e.g. (WUG|Wug|WhatsUp|Whatsup|Infra|FortiGate|...)
Then refresh the snapshot and republish the NOC hub:
  cd ~/hubs; set -a; source ~/.config/cabi/grafana.env; set +a
  kubectl -n monitoring port-forward svc/grafana 3000:80 >/dev/null 2>&1 & sleep 3
  export GRAFANA_URL=http://127.0.0.1:3000
  python3 publish_hubs.py noc --snapshot && python3 publish_hubs.py noc && python3 publish_hubs.py noc --apply
  kill %1; git add -A && git commit -qm "NOC: Infrastructure tab (WhatsUp Gold replacement)"
EOF
fi

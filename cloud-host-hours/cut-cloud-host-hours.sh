#!/usr/bin/env bash
# Stops Grafana Cloud billing "Kubernetes Monitoring host hours" for the on-prem nodes.
# Cause: remote write sends raw kube-state-metrics (kube_node_*, kube_deployment_*) to Grafana Cloud,
# and Grafana Cloud counts every node seen in kube-state-metrics as a billable host (11 nodes = ~264 host hours a day).
# Fix:  send node Ready/pressure as cabi:* summary series instead (cloud-node-rules.yaml), stop sending the raw
#       kube_* metrics, and point the keep-alive dashboard at the new series. Nothing changes on-prem.
#
# Run on kubernetes-master-01 from the folder that holds:
#   cloud-node-rules.yaml  prom-stack-scrapeconfig.yaml (your live copy)  cloud-k8s-dashboard.json  grafana-cloud-dashboards.sh
#   ./cut-cloud-host-hours.sh            show the changes, ask, then apply
# Backups: *.bak-<date> next to each edited file. Undo: copy the .bak back and run the helm command printed below.
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring; REL=prom-stack; D=$(date +%Y%m%d-%H%M%S)
VALUES=${VALUES:-prom-stack-scrapeconfig.yaml}; DASH=${DASH:-cloud-k8s-dashboard.json}
for f in cloud-node-rules.yaml "$VALUES" "$DASH"; do [ -s "$f" ] || { echo "missing ./$f"; exit 1; }; done
sed -i 's/\r$//' cloud-node-rules.yaml "$VALUES" "$DASH"

echo "== 1. Summary rules (cabi:k8s_node_ready, cabi:k8s_node_pressure:count)"
kubectl apply -f cloud-node-rules.yaml

echo "== 2. Remote-write filter: stop sending raw kube-state-metrics to Grafana Cloud"
cp "$VALUES" "$VALUES.bak-$D"
python3 - "$VALUES" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read(); o = s
for m in ("kube_node_status_condition", "kube_node_info", "kube_deployment_status_replicas_available", "kube_deployment_spec_replicas"):
    s = re.sub(r'(?<=[ |>-])' + m + r'\|', '', s)      # remove "name|" from the keep regex
    s = re.sub(r'\|' + m + r'(?=\s*\n)', '', s)       # ...or "|name" at the end of it
if "up;kube-state-metrics" not in s:                  # also drop up{job="kube-state-metrics"} (another kube-state-metrics series)
    s = s.replace("          # labels nobody needs off-site\n",
        "          # no kube-state-metrics series at all (Grafana Cloud bills host hours for nodes it sees there)\n"
        "          - sourceLabels: [__name__, job]\n"
        "            regex: up;kube-state-metrics\n"
        "            action: drop\n"
        "          # labels nobody needs off-site\n", 1)
if s == o: print("  (already changed - nothing to do)")
open(p, "w").write(s)
left = re.findall(r'\bkube_[a-z_]+', s.split("writeRelabelConfigs")[1].split("action: keep")[1].split("\n          -")[0]) if "writeRelabelConfigs" in s else []
print("  kube_* metrics still in the keep list:", ", ".join(left) or "none")
PY
diff -u "$VALUES.bak-$D" "$VALUES" || true

echo "== 3. Keep-alive dashboard: use the new summary series"
cp "$DASH" "$DASH.bak-$D"
python3 - "$DASH" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); n = 0
new = {
 'count(kube_node_status_condition{condition="Ready",status="true"} == 0) or vector(0)': 'count(cabi:k8s_node_ready == 0) or vector(0)',
 'max by (node) (kube_node_status_condition{condition="Ready",status="true"})': 'max by (node) (cabi:k8s_node_ready)',
 'sum by (node) (kube_node_status_condition{condition=~"MemoryPressure|DiskPressure|PIDPressure",status="true"})': 'max by (node) (cabi:k8s_node_pressure:count)',
}
def walk(panels):
    global n
    for pn in panels:
        for t in pn.get("targets", []):
            if t.get("expr") in new: t["expr"] = new[t["expr"]]; n += 1
        walk(pn.get("panels", []))
walk(d.get("panels", []))
json.dump(d, open(p, "w"), indent=1)
left = [t["expr"] for pn in d["panels"] for t in pn.get("targets", []) if "kube_" in t.get("expr", "")]
print(f"  {n} queries changed; raw kube_* queries left: {len(left)}")
for e in left: print("   ", e)
PY

echo
read -r -p "Apply the remote-write change to $REL now (helm upgrade --reuse-values)? [y/N] " a
if [[ $a =~ ^[Yy] ]]; then
  CHART=$(helm list -n $NS -f "^$REL\$" -o json | jq -r '.[0].chart')            # e.g. kube-prometheus-stack-82.10.3
  VER=${CHART##*-}; REPO=$(helm repo list -o json | jq -r '[.[] | select(.url | test("prometheus-community"))][0].name // "prometheus-community"')
  echo "  helm upgrade $REL $REPO/kube-prometheus-stack --version $VER -n $NS --reuse-values -f $VALUES"
  helm upgrade "$REL" "$REPO/kube-prometheus-stack" --version "$VER" -n $NS --reuse-values -f "$VALUES" >/dev/null
  echo "  done - Prometheus reloads its config within a minute"
  sleep 60
  kubectl -n $NS get prometheus -o jsonpath='{range .items[*].spec.remoteWrite[*].writeRelabelConfigs[0]}{.regex}{"\n"}{end}' | grep -q kube_node_info \
    && echo "  WARNING: live config still sends kube_node_info - check the helm output" \
    || echo "  live config checked: no kube_node_* in the remote-write filter"
else
  echo "  skipped - run later: helm upgrade $REL <repo>/kube-prometheus-stack --version <current> -n $NS --reuse-values -f $VALUES"
fi
echo
echo "Next: upload the dashboard to Grafana Cloud:  ./grafana-cloud-dashboards.sh   (asks for the service account token)"
echo "Then check tomorrow: Grafana Cloud > Cost management > Kubernetes Monitoring host hours - the daily bar should fall to ~0."

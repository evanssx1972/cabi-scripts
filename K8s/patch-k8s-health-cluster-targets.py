#!/usr/bin/env python3
"""k8s-health-summary.sh: the "Prometheus" line counts only the cluster's own scrape targets.
Targets from ScrapeConfigs (linux, windows, ad-dc, infra-*: servers and devices outside the cluster, covered by the NOC
alerts and digest) are ignored. ServiceMonitor / PodMonitor targets (apiserver, kubelet, etcd, node-exporter, ingress,
Longhorn, RabbitMQ, exporters, the monitoring stack) still count. New outside monitoring added as a ScrapeConfig stays
out automatically.
  python3 patch-k8s-health-cluster-targets.py            show the diff (writes nothing)
  python3 patch-k8s-health-cluster-targets.py --apply    back up, write, bash -n check (restores the backup if that fails)
  --file PATH                                            other location (default ~/scripts/k8s-health-summary.sh)"""
import os, sys, difflib, shutil, time, subprocess
F = os.path.expanduser(sys.argv[sys.argv.index("--file") + 1] if "--file" in sys.argv else "~/scripts/k8s-health-summary.sh")
src = open(F).read(); new = src
CHANGES = [
 ("""    UP_JSON=$(prom_query 'up{job!="windows"}' 2>>"$WORK/errors.txt")\n""",
  """    # cluster targets only: ScrapeConfig targets (outside servers/devices) are covered by the NOC alerts, not here
    UP_JSON=$(k get --raw "/api/v1/namespaces/$PROM_NS/services/$PROM_SP/proxy/api/v1/targets?state=active" 2>>"$WORK/errors.txt")
    UP_SEL='.data.activeTargets[]? | select(.scrapePool | startswith("scrapeConfig/") | not)'
"""),
 ("""    UP_TOTAL=$(jq '.data.result | length' <<<"${UP_JSON:-{\\}}" 2>/dev/null || echo 0)
    UP_DOWN=$(jq -r '[.data.result[] | select(.value[1] == "0") | .metric.job] | unique | join(", ")' <<<"${UP_JSON:-{\\}}" 2>/dev/null)
    if [[ -n $UP_DOWN ]]; then record platform "Prometheus" "DEGRADED" "$UP_TOTAL targets, some down: $UP_DOWN"
    else record platform "Prometheus" "HEALTHY" "all $UP_TOTAL scrape targets up"; fi
""",
  """    UP_TOTAL=$(jq "[$UP_SEL] | length" <<<"${UP_JSON:-{\\}}" 2>/dev/null || echo 0)
    UP_DOWN=$(jq -r "[$UP_SEL | select(.health == \\"down\\") | .labels.job] | unique | join(\\", \\")" <<<"${UP_JSON:-{\\}}" 2>/dev/null)
    if [[ -n $UP_DOWN ]]; then record platform "Prometheus" "DEGRADED" "$UP_TOTAL cluster targets, some down: $UP_DOWN"
    else record platform "Prometheus" "HEALTHY" "all $UP_TOTAL cluster scrape targets up (outside servers are in the NOC email)"; fi
"""),
]
for old, rep in CHANGES:
    if rep in new: print("already done:", rep.strip().splitlines()[0][:80]); continue
    if old not in new: sys.exit(f"COULD NOT FIND this code in {F} - nothing changed:\n{old}")
    new = new.replace(old, rep, 1)
others = [l for l in new.splitlines() if "UP_JSON" in l and "UP_SEL" not in l and "UP_JSON=$(k get" not in l]
if others: sys.exit("UP_JSON is used elsewhere too - stopping, nothing changed:\n" + "\n".join(others))
if new == src: print("Nothing to change."); sys.exit(0)
sys.stdout.writelines(difflib.unified_diff(src.splitlines(True), new.splitlines(True), F, F + " (new)"))
if "--apply" not in sys.argv: print("\nDRY RUN - nothing written. Run again with --apply."); sys.exit(0)
b = f"{F}.bak-{time.strftime('%Y%m%d-%H%M')}"; shutil.copy2(F, b); open(F, "w").write(new)
r = subprocess.run(["bash", "-n", F], capture_output=True, text=True)
if r.returncode: shutil.copy2(b, F); sys.exit(f"bash -n failed, backup restored:\n{r.stderr}")
print(f"\nWritten. bash -n OK.\nBackup:   {b}\nRollback: cp {b} {F}")

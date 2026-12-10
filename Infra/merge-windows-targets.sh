#!/usr/bin/env bash
# Adds Windows servers to Prometheus' live list (ScrapeConfig monitoring/windows-servers) - never removes or replaces anything.
#   ~/infra/merge-windows-targets.sh ~/windows-targets-add.txt        (file from Deploy-WindowsExporter.ps1: "os fqdn:port" per line)
#   ~/infra/merge-windows-targets.sh - <<< "2019 hq-as1.cabi.org:9182"  (or type them in)
# Takes a backup first: ~/windows-servers-backup-<date-time>.yaml  (restore: kubectl apply -f <backup>)
set -euo pipefail
SRC="${1:?usage: merge-windows-targets.sh <windows-targets-add.txt | ->}"
BK=~/windows-servers-backup-$(date +%F-%H%M).yaml
kubectl -n monitoring get scrapeconfig windows-servers -o yaml > "$BK"
echo "backup: $BK"
python3 - "$SRC" <<'PY'
import json, subprocess, sys
src = sys.argv[1]
text = sys.stdin.read() if src == "-" else open(src, encoding="utf-8-sig").read()
sc = json.loads(subprocess.check_output(["kubectl", "-n", "monitoring", "get", "scrapeconfig", "windows-servers", "-o", "json"]))
groups = sc["spec"].setdefault("staticConfigs", [])
have = {t.split(":")[0].split(".")[0].lower() for g in groups for t in g.get("targets", [])}
added, already = [], []
for line in text.replace("\r", "").splitlines():
    line = line.strip()
    if not line or line.startswith("#"): continue
    parts = line.split()
    os_, tgt = (parts[0], parts[1]) if len(parts) > 1 else ("other", parts[0])
    if ":" not in tgt: tgt += ":9182"
    short = tgt.split(":")[0].split(".")[0].lower()
    if short in have: already.append(short); continue
    grp = next((g for g in groups if (g.get("labels") or {}).get("os") == os_), None)
    if grp is None:
        grp = {"labels": {"os": os_}, "targets": []}; groups.append(grp)
    grp["targets"].append(tgt.lower()); have.add(short); added.append(short)
for k in ("resourceVersion", "uid", "creationTimestamp", "generation", "managedFields", "annotations"): sc["metadata"].pop(k, None)
json.dump(sc, open("/tmp/windows-servers.json", "w"), indent=1)
print("adding:", ", ".join(added) or "nothing")
print("already listed:", ", ".join(already) or "none")
print("total servers after merge:", sum(len(g.get("targets", [])) for g in groups))
PY
kubectl apply -f /tmp/windows-servers.json
echo "Prometheus picks the change up in 2-5 minutes. Then: cd ~/infra && ./install-infra.sh --agents"

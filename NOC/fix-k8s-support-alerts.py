#!/usr/bin/env python3
"""Tidies the Kubernetes support alerts (NOC digest item 7).
  python3 fix-k8s-support-alerts.py              dry run: shows what would change, changes nothing
  python3 fix-k8s-support-alerts.py --apply      backs up both rules to ~/digest-review/, then applies
  add --warning to make 'support ended' a warning instead of critical
1. PrometheusRule cabi-health-script-alerts: KubernetesSupportEndingSoon ("ends in -50 days") becomes two alerts
     KubernetesSupportEnded       (critical)  "On-prem Kubernetes version is OUT OF SUPPORT - support ended 50 days ago"
     KubernetesSupportEndingSoon  (warning)   "AKS version support ends in 12 days"   (0-29 days left)
2. PrometheusRule cabi-website-alerts: removes its old copy of the cabi.health-script group (the same 4 alerts as
   cabi-health-script-alerts, older thresholds) - this is why the support alert appeared twice in the digest.
Rollback: kubectl apply -f ~/digest-review/<rule>-before-<time>.json for each of the two backups."""
import json, os, subprocess, sys, time
NS = "monitoring"; APPLY = "--apply" in sys.argv; SEV = "warning" if "--warning" in sys.argv else "critical"
BK = os.path.expanduser("~/digest-review"); os.makedirs(BK, exist_ok=True); TS = time.strftime("%Y%m%d-%H%M")

def k(*a, inp=None):
    r = subprocess.run(["kubectl", "-n", NS, *a], input=inp, text=True, capture_output=True)
    if r.returncode: sys.exit(f"kubectl {' '.join(a[:3])} failed: {r.stderr.strip()}")
    return r.stdout
def get(name): return json.loads(k("get", "prometheusrule", name, "-o", "json"))
def clean(o):
    for f in ("resourceVersion", "uid", "creationTimestamp", "managedFields", "generation"): o["metadata"].pop(f, None)
    o["metadata"].get("annotations", {}).pop("kubectl.kubernetes.io/last-applied-configuration", None); o.pop("status", None); return o

WHO = '{{ if eq $labels.job "aks-health-summary" }}AKS{{ else }}On-prem Kubernetes{{ end }}'
NEW = [
    {"alert": "KubernetesSupportEnded", "expr": "-(min by (job) (cabi_health_k8s_support_days_left) < 0)", "for": "1h",
     "labels": {"severity": SEV},
     "annotations": {"summary": WHO + ' version is OUT OF SUPPORT - support ended {{ $value | printf "%.0f" }} days ago',
                     "description": "No more security fixes for this Kubernetes version. Upgrade the cluster (Kubernetes hub)."}},
    {"alert": "KubernetesSupportEndingSoon", "expr": "(min by (job) (cabi_health_k8s_support_days_left) < 30) >= 0", "for": "1h",
     "labels": {"severity": "warning"},
     "annotations": {"summary": WHO + ' version support ends in {{ $value | printf "%.0f" }} days',
                     "description": "Plan the cluster upgrade before support ends."}}]

hs, ws = get("cabi-health-script-alerts"), get("cabi-website-alerts")
changes = []
# 1. split the support alert (skipped if already split)
for g in hs["spec"]["groups"]:
    names = [r.get("alert") for r in g["rules"]]
    if "KubernetesSupportEndingSoon" in names and "KubernetesSupportEnded" not in names:
        i = names.index("KubernetesSupportEndingSoon")
        g["rules"] = g["rules"][:i] + NEW + g["rules"][i + 1:]
        changes.append(f"cabi-health-script-alerts/{g['name']}: KubernetesSupportEndingSoon -> KubernetesSupportEnded ({SEV}) + KubernetesSupportEndingSoon (0-29 days)")
# 2. drop the duplicate group from the website rules (only if the real one exists)
dup = [g for g in ws["spec"]["groups"] if g["name"] == "cabi.health-script"]
if dup and any(g["name"] == "cabi.health-script" for g in hs["spec"]["groups"]):
    ws["spec"]["groups"] = [g for g in ws["spec"]["groups"] if g["name"] != "cabi.health-script"]
    changes.append(f"cabi-website-alerts: removed duplicate group cabi.health-script ({', '.join(r.get('alert','') for r in dup[0]['rules'])})")
if not changes: sys.exit("Nothing to change - already done.")
print("\n".join("  " + c for c in changes))
if not APPLY:
    for o in (hs, ws): k("apply", "--dry-run=server", "-f", "-", inp=json.dumps(clean(json.loads(json.dumps(o)))))
    sys.exit("\nServer dry run OK - nothing changed. Run again with --apply.")
for name in ("cabi-health-script-alerts", "cabi-website-alerts"):
    open(f"{BK}/{name}-before-{TS}.json", "w").write(json.dumps(clean(get(name)), indent=1))
for o in (hs, ws): print(k("apply", "-f", "-", inp=json.dumps(clean(o))).strip())
print(f"\nBackups: {BK}/cabi-health-script-alerts-before-{TS}.json, {BK}/cabi-website-alerts-before-{TS}.json")

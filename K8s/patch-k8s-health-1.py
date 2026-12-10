#!/usr/bin/env python3
"""k8s-health-summary.sh (on-prem) changes (16 Nov 2026) - same as patch-aks-health-3.py for AKS:
 1. Kubernetes version: while an upgrade is planned the "K8s Version" line says PLANNED (blue) with the plan,
    instead of DEGRADED / FAILED (out of support), and is not counted as a problem. Set by K8S_UPGRADE_PLANNED;
    it alerts again automatically after K8S_UPGRADE_PLANNED_UNTIL, or straight away if you empty K8S_UPGRADE_PLANNED.
 2. INFO and PLANNED are understood as OK statuses (blue) - INFO wasn't defined in this script before.
 (cabi-push-metrics.sh, shared with the AKS report, is changed by patch-aks-health-3.py.)
  python3 patch-k8s-health-1.py            show the changes (writes nothing)
  python3 patch-k8s-health-1.py --apply    back up the script, then write the changes
  --file PATH                              other location (default ~/scripts/k8s-health-summary.sh)"""
import os, sys, difflib, shutil, time, subprocess
P = os.path.expanduser(sys.argv[sys.argv.index("--file") + 1] if "--file" in sys.argv else "~/scripts/k8s-health-summary.sh")
src = open(P).read(); s = src; notes = []

def rep(old, new, what):
    global s
    if new.strip() and new in s: notes.append(f"{what}: already done"); return
    if old not in s: notes.append(f"{what}: COULD NOT FIND the code to change - skipped"); return
    s = s.replace(old, new, 1)

rep('K8S_EOL_FALLBACK="1.33=2026-06-28 1.34=2026-10-27 1.35=2027-02-28 1.36=2027-06-28"\n',
    'K8S_EOL_FALLBACK="1.33=2026-06-28 1.34=2026-10-27 1.35=2027-02-28 1.36=2027-06-28"\n'
    '# While an upgrade is planned, the version line shows PLANNED (blue, not counted as a problem) with this text instead of\n'
    '# DEGRADED/FAILED. Empty it once upgraded. After K8S_UPGRADE_PLANNED_UNTIL it alerts again.\n'
    "K8S_UPGRADE_PLANNED='upgrade planned - work plan W004 (dev, staging and AKS to a supported version), due 30 Nov 2026'\n"
    'K8S_UPGRADE_PLANNED_UNTIL=2026-12-31\n',
    "upgrade-planned settings")
rep('rank() { case $1 in HEALTHY|DISABLED) echo 0;;', 'rank() { case $1 in HEALTHY|DISABLED|INFO|PLANNED) echo 0;;', "INFO/PLANNED rank as OK")
rep('[[ $3 == HEALTHY || $3 == DISABLED ]] || PROBLEMS=$((PROBLEMS + 1))',
    '[[ $3 == HEALTHY || $3 == DISABLED || $3 == INFO || $3 == PLANNED ]] || PROBLEMS=$((PROBLEMS + 1))',
    "INFO/PLANNED not counted as problems")
rep('        DISABLED)                 echo "#757575" ;;',
    '        INFO|PLANNED)             echo "#1565c0" ;;\n        DISABLED)                 echo "#757575" ;;', "INFO/PLANNED shown in blue")
rep('    record platform "K8s Version" "$K8S_ST" "$K8S_DETAIL"',
    '    if [[ -n ${K8S_UPGRADE_PLANNED:-} && $K8S_ST =~ ^(DEGRADED|FAILED)$ ]] && ! [[ $(date +%F) > ${K8S_UPGRADE_PLANNED_UNTIL:-9999-12-31} ]]; then\n'
    '        K8S_DETAIL="$K8S_UPGRADE_PLANNED · $K8S_DETAIL"; K8S_ST=PLANNED\n'
    '    fi\n'
    '    record platform "K8s Version" "$K8S_ST" "$K8S_DETAIL"',
    "K8s Version uses PLANNED while the upgrade is planned")

for n in notes: print("NOTE:", n)
if s == src: print("Nothing to change."); sys.exit(0)
sys.stdout.writelines(difflib.unified_diff(src.splitlines(True), s.splitlines(True), "before", "after", n=1))
if "--apply" in sys.argv:
    b = P + ".bak-" + time.strftime("%Y%m%d-%H%M"); shutil.copy2(P, b)
    open(P, "w").write(s)
    if subprocess.run(["bash", "-n", P]).returncode != 0:
        shutil.copy2(b, P); sys.exit("Syntax check failed - original restored.")
    print("\nSaved. Backup of the old version:", b)
else:
    print("\nNothing written. Run again with --apply to save these changes.")

#!/usr/bin/env python3
"""aks-health-summary.sh changes (16 Nov 2026):
 1. cabi.org is no longer hosted on AKS or on-prem: left out of the website check (SITE_EXCLUDE_REGEX).
 2. Kubernetes version: while an upgrade is planned the "K8s Version" line says PLANNED (blue) with the plan,
    instead of DEGRADED/FAILED, and is not counted as a problem. Set by K8S_UPGRADE_PLANNED; it alerts again
    automatically after K8S_UPGRADE_PLANNED_UNTIL, or straight away if you empty K8S_UPGRADE_PLANNED.
 3. cabi-push-metrics.sh: PLANNED and INFO lines are published to Grafana as healthy (value 1), so the dashboards
    don't show them as problems. (INFO was already treated as OK in the email but showed as a problem in Grafana.)
  python3 patch-aks-health-3.py            show the changes (writes nothing)
  python3 patch-aks-health-3.py --apply    back up both files, then write the changes
  --file PATH / --metrics PATH             other locations (defaults: ~/scripts/aks-health-summary.sh, ~/scripts/cabi-push-metrics.sh)"""
import os, sys, difflib, shutil, time, subprocess

def arg(name, default):
    return os.path.expanduser(sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default)

FILES = {"report": arg("--file", "~/scripts/aks-health-summary.sh"),
         "metrics": arg("--metrics", "~/scripts/cabi-push-metrics.sh")}
src = {k: open(p).read() if os.path.exists(p) else None for k, p in FILES.items()}
new = dict(src); notes = []

def rep(f, old, newtxt, what):
    s = new[f]
    if s is None: notes.append(f"{what}: {FILES[f]} not found - skipped"); return
    if newtxt.strip() and newtxt in s: notes.append(f"{what}: already done"); return
    if old not in s: notes.append(f"{what}: COULD NOT FIND the code to change - skipped"); return
    new[f] = s.replace(old, newtxt, 1)

# 1. cabi.org off the website check
rep("report", "SITE_EXCLUDE_REGEX=''        # hostnames not to check, e.g. '^test\\.|\\.internal$'",
    "SITE_EXCLUDE_REGEX='^cabi\\.org$'   # hostnames not to check, e.g. '^test\\.|\\.internal$'\n"
    "                                    # cabi.org: no longer hosted on AKS or on-prem (16 Nov 2026)",
    "cabi.org excluded from the website check")

# 2. PLANNED status for the Kubernetes version
rep("report", "# Websites: every hostname in the cluster's Ingress rules is checked over HTTPS from this host -",
    "# Kubernetes version: while an upgrade is planned, the version line shows PLANNED (blue, not counted as a problem)\n"
    "# with this text instead of DEGRADED/FAILED. Empty it once upgraded. After K8S_UPGRADE_PLANNED_UNTIL it alerts again.\n"
    "K8S_UPGRADE_PLANNED='upgrade planned - work plan W004 (dev, staging and AKS to a supported version), due 30 Nov 2026'\n"
    "K8S_UPGRADE_PLANNED_UNTIL=2026-12-31\n\n"
    "# Websites: every hostname in the cluster's Ingress rules is checked over HTTPS from this host -",
    "upgrade-planned settings")
rep("report", 'rank() { case $1 in HEALTHY|DISABLED|INFO) echo 0;;',
    'rank() { case $1 in HEALTHY|DISABLED|INFO|PLANNED) echo 0;;', "PLANNED ranks as OK")
rep("report", "[[ $3 == HEALTHY || $3 == DISABLED || $3 == INFO ]] || PROBLEMS=$((PROBLEMS + 1))",
    "[[ $3 == HEALTHY || $3 == DISABLED || $3 == INFO || $3 == PLANNED ]] || PROBLEMS=$((PROBLEMS + 1))",
    "PLANNED not counted as a problem")
rep("report", '        INFO)                     echo "#1565c0" ;;',
    '        INFO|PLANNED)             echo "#1565c0" ;;', "PLANNED shown in blue")
rep("report", 'record platform "K8s Version" "${V_STATE:-UNKNOWN}" "${V_DETAIL:-could not determine}"',
    'if [[ -n ${K8S_UPGRADE_PLANNED:-} && ${V_STATE:-} =~ ^(DEGRADED|FAILED)$ ]] && ! [[ $(date +%F) > ${K8S_UPGRADE_PLANNED_UNTIL:-9999-12-31} ]]; then\n'
    '    V_DETAIL="$K8S_UPGRADE_PLANNED · ${V_DETAIL}"; V_STATE=PLANNED\n'
    'fi\n'
    'record platform "K8s Version" "${V_STATE:-UNKNOWN}" "${V_DETAIL:-could not determine}"',
    "K8s Version uses PLANNED while the upgrade is planned")

# 3. Grafana metrics
rep("metrics", 'case "$status" in HEALTHY|OK) v=1 ;;', 'case "$status" in HEALTHY|OK|INFO|PLANNED) v=1 ;;',
    "PLANNED/INFO published as healthy")

for n in notes: print("NOTE:", n)
changed = [k for k in FILES if new[k] != src[k]]
if not changed: print("Nothing to change."); sys.exit(0)
for k in changed:
    sys.stdout.writelines(difflib.unified_diff(src[k].splitlines(True), new[k].splitlines(True), FILES[k] + " (before)", FILES[k] + " (after)", n=1))
if "--apply" in sys.argv:
    stamp = time.strftime("%Y%m%d-%H%M")
    for k in changed:
        b = FILES[k] + ".bak-" + stamp; shutil.copy2(FILES[k], b)
        open(FILES[k], "w").write(new[k])
        if subprocess.run(["bash", "-n", FILES[k]]).returncode != 0:
            shutil.copy2(b, FILES[k]); sys.exit(f"Syntax check failed on {FILES[k]} - original restored.")
        print(f"\nSaved {FILES[k]}. Backup: {b}")
else:
    print("\nNothing written. Run again with --apply to save these changes.")

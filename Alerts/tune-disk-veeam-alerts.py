#!/usr/bin/env python3
# 2026-12-15 (Steve): disk warnings at 95% used, criticals at 98% used.
#   Veeam: VeeamJobFailed only for failed runs that ended in the last 3 days;
#   VeeamNoRecentSuccess fires from 2 to 5 days without success, then stops.
# Default = dry run: backs up the live rules, shows kubectl diff, lists the source files it would edit.
#   ~/scripts/tune-disk-veeam-alerts.py            (dry run)
#   ~/scripts/tune-disk-veeam-alerts.py --apply    (apply live rules + edit source files, .bak kept)
# Rollback: kubectl apply -f ~/rule-backups/<time>/<rule>.yaml  and restore the .bak-<time> files.
import glob, json, os, re, subprocess, sys, time

APPLY = "--apply" in sys.argv
TS = time.strftime("%Y-%m-%d-%H%M")
BK = os.path.expanduser("~/rule-backups/" + TS)

# (rule, alert, old, new) - criticals before warnings so file edits don't chain
CH = [
    ("cabi-windows-alerts", "WindowsDiskFreeCritical", "percent < 5", "percent < 2"),
    ("cabi-windows-alerts", "WindowsDiskFreeLow", "percent < 15", "percent < 5"),
    ("cabi-linux-alerts", "LinuxDiskFreeCritical", "percent < 5", "percent < 2"),
    ("cabi-linux-alerts", "LinuxDiskFreeLow", "percent < 15", "percent < 5"),
    ("ad-dc-alerts", "DomainControllerDiskCritical", '[A-Z]:"}) > 95', '[A-Z]:"}) > 98'),
    ("ad-dc-alerts", "DomainControllerDiskLow", '[A-Z]:"}) > 85', '[A-Z]:"}) > 95'),
    ("cabi-vmware-alerts", "VMwareDatastoreCriticallyFull", "capacity_size) > 95", "capacity_size) > 98"),
    ("cabi-vmware-alerts", "VMwareDatastoreAlmostFull", "capacity_size) > 85", "capacity_size) > 95"),
    ("cabi-veeam-alerts", "VeeamRepositoryCritical", "capacity_bytes) < 3", "capacity_bytes) < 2"),
    ("cabi-veeam-alerts", "VeeamRepositoryAlmostFull", "capacity_bytes) < 10", "capacity_bytes) < 5"),
    ("cabi-aks-perf-alerts", "AKSNodeDiskHigh", "fs_capacity_bytes > 85", "fs_capacity_bytes > 95"),
    ("cabi-aks-perf-alerts", "AKSVolumeAlmostFull", "pvc_capacity_bytes) > 85", "pvc_capacity_bytes) > 95"),
    ("cabi-aks-perf-alerts", "AKSVolumeAlmostFull", "capacity_bytes) > 90)", "capacity_bytes) > 95)"),
    ("cabi-capacity-alerts", "LonghornDiskOver85Percent", "capacity_bytes) > 85", "capacity_bytes) > 95"),
    ("cabi-mssql-alerts", "MssqlVolumeFreeLow", 'size_bytes{job="mssql"} < 10', 'size_bytes{job="mssql"} < 5'),
    ("cabi-vcd-alerts", "VMwareVcdStorageQuotaHigh", "> 0) > 85", "> 0) > 95"),
    ("cabi-veeam-alerts", "VeeamJobFailed", "(veeam_job_last_result) == 2",
     "(veeam_job_last_result) == 2 and on (server, job_name, type)"
     " (time() - max by (server, job_name, type) (veeam_job_last_end_timestamp) < 259200)"),
    ("cabi-veeam-alerts", "VeeamNoRecentSuccess", "> 172800", "> 172800 < 432000"),
]

def sh(cmd, out=None):
    r = subprocess.run(cmd, capture_output=True, text=True)
    if out: open(out, "w").write(r.stdout)
    return r

os.makedirs(BK, exist_ok=True)
rules = sorted({c[0] for c in CH})
problems = []

# ---- live rules
for name in rules:
    r = sh(["kubectl", "-n", "monitoring", "get", "prometheusrule", name, "-o", "json"])
    if r.returncode:
        problems.append("rule %s not found - skipped" % name); continue
    sh(["kubectl", "-n", "monitoring", "get", "prometheusrule", name, "-o", "yaml"], os.path.join(BK, name + ".yaml"))
    obj = json.loads(r.stdout)
    for rule_name, alert, old, new in CH:
        if rule_name != name: continue
        hit = [x for g in obj["spec"]["groups"] for x in g["rules"] if x.get("alert") == alert]
        if not hit:
            problems.append("%s: %s not found" % (name, alert)); continue
        for x in hit:
            if new in x["expr"]: continue   # already done - safe to re-run
            if x["expr"].count(old) != 1:
                problems.append("%s: %s - expected text not found once, left as is" % (name, alert)); continue
            x["expr"] = x["expr"].replace(old, new)
    md = obj["metadata"]
    for k in ("resourceVersion", "uid", "creationTimestamp", "generation", "managedFields"): md.pop(k, None)
    (md.get("annotations") or {}).pop("kubectl.kubernetes.io/last-applied-configuration", None)
    f = os.path.join(BK, name + ".new.json")
    json.dump(obj, open(f, "w"), indent=1)
    if APPLY:
        print(sh(["kubectl", "apply", "-f", f]).stdout.strip())
    else:
        print("==== diff %s" % name)
        print(sh(["kubectl", "diff", "-f", f]).stdout)

# ---- source files on the master (so a reinstall keeps the change)
home = os.path.expanduser("~")
files = [p for p in glob.glob(home + "/*.yaml") + glob.glob(home + "/*/*.yaml") + glob.glob(home + "/*/*/*.yaml")
         if ".bak" not in p and "backup" not in p and "-live-" not in p and "/rule-backups/" not in p]
print("==== source files")
for name in rules:
    found = False
    for p in files:
        t = open(p).read()
        if "PrometheusRule" not in t or not re.search(r"^\s*name:\s*['\"]?%s['\"]?\s*$" % re.escape(name), t, re.M):
            continue
        found = True; t2 = t; notes = []
        for rule_name, alert, old, new in CH:
            if rule_name != name: continue
            if new in t2: continue   # already done
            for o, n in ((old, new), (old.replace('"', '\\"'), new.replace('"', '\\"'))):
                if t2.count(o) == 1:
                    t2 = t2.replace(o, n); break
            else:
                notes.append(alert)
        if notes: problems.append("%s: edit by hand for %s" % (p, ", ".join(notes)))
        if t2 != t:
            if APPLY:
                open(p + ".bak-" + TS, "w").write(t); open(p, "w").write(t2); print("updated", p)
            else:
                print("would update", p)
    if not found: problems.append("no source file found for %s (live rule still changed)" % name)

print("==== backups in", BK)
for x in problems: print("NOTE:", x)
print("Dry run only - nothing changed. Re-run with --apply." if not APPLY else "Applied.")

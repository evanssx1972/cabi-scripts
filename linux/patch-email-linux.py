#!/usr/bin/env python3
"""Adds Linux server alerts (alertname Linux*) to Alertmanager email routing in prom-stack-email.yaml:
   - routed to infra-email (s.evans, s.steele, m.sharma); warnings to the 08:05 digest except LinuxExporterDown
   - email button links to the Linux Servers dashboard (/d/cabi-linux)
   - inhibits: server not reporting hides its other alerts; disk critical hides disk low/filling
Usage:  python3 patch-email-linux.py ~/prom-stack-email.yaml     (writes a .bak-<date> copy first; safe to re-run)"""
import sys, shutil, datetime
p = sys.argv[1] if len(sys.argv) > 1 else "prom-stack-email.yaml"
s = open(p).read()
if "cabi-linux" in s and "LinuxExporterDown" in s:
    print("Already patched - nothing to do."); sys.exit(0)
changes = [
    ('{{ if match "^Windows" $a }}https://internal-grafana.cabi.org/d/cabi-windows',
     '{{ if match "^Linux" $a }}https://internal-grafana.cabi.org/d/cabi-linux{{ else if match "^Windows" $a }}https://internal-grafana.cabi.org/d/cabi-windows'),
    ('{{ if match "^Windows" $a }}Windows Server Health',
     '{{ if match "^Linux" $a }}Linux Servers{{ else if match "^Windows" $a }}Windows Server Health'),
    ("matchers: ['alertname =~ \"(VMware|Wug|UptimeRobot|Veeam|Windows).*\"']",
     "matchers: ['alertname =~ \"(VMware|Wug|UptimeRobot|Veeam|Windows|Linux).*\"']"),
    ("alertname !~ \"VeeamJobFailed|WindowsExporterDown|",
     "alertname !~ \"VeeamJobFailed|WindowsExporterDown|LinuxExporterDown|"),
]
for old, new in changes:
    if s.count(old) != 1:
        sys.exit(f"STOP - expected text found {s.count(old)} times (file differs from the expected version), nothing written:\n  {old}")
    s = s.replace(old, new)
anchor = "      # server not reporting: its disk/CPU/memory/service alerts are stale\n"
if s.count(anchor) != 1:
    sys.exit("STOP - could not find the inhibit_rules 'server not reporting' comment, nothing written")
ind = anchor[:len(anchor) - len(anchor.lstrip())]
block = (f"{ind}- source_matchers: ['alertname = \"LinuxExporterDown\"']\n"
         f"{ind}  target_matchers: ['alertname =~ \"Linux(Disk|Cpu|Memory|Swap|Service|MarkLogic|Clock|Filesystem).*\"']\n"
         f"{ind}  equal: [instance]\n"
         f"{ind}- source_matchers: ['alertname = \"LinuxDiskFreeCritical\"']\n"
         f"{ind}  target_matchers: ['alertname =~ \"LinuxDiskFreeLow|LinuxDiskFillingFast\"']\n"
         f"{ind}  equal: [instance, mountpoint]\n")
s = s.replace(anchor, anchor + block)
bak = f"{p}.bak-{datetime.datetime.now():%Y%m%d-%H%M}"
shutil.copy2(p, bak)
open(p, "w").write(s)
print(f"Patched {p} (backup {bak}). Now run the helm upgrade.")

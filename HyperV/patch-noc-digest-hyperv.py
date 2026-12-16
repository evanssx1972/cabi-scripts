#!/usr/bin/env python3
"""Puts Hyper-V into the NOC morning digest (noc-digest.sh) and the NOC area tiles.
   python3 patch-noc-digest-hyperv.py [noc-digest.sh] [alert_areas.py]
   defaults: ~/scripts/noc-digest.sh  ~/hubs/alert_areas.py   (keeps a .bak of each; safe to run twice)

1. noc-digest.sh, "Key numbers": five Hyper-V tiles (link to NOC > Hyper-V)
     cluster nodes down | lowest CSV free % | replicas not healthy | longest replica lag (minutes) | checkpoint / VM issues
   Red tiles make the digest ACTION NEEDED, amber ones CHECK (same as the other key numbers).
2. alert_areas.py: HyperV* alerts count in the "Storage & VMware" area tile (they were landing in "Other").
   Hyper-V warning/critical alerts were already listed in "Alerts firing now" and "Fired overnight" - no change needed there."""
import os, re, shutil, sys

D = os.path.expanduser(sys.argv[1] if len(sys.argv) > 1 else "~/scripts/noc-digest.sh")
A = os.path.expanduser(sys.argv[2] if len(sys.argv) > 2 else "~/hubs/alert_areas.py")
L = "cabi-hub-noc?dtab=hyper-v"
TILES = (
    f'Hyper-V cluster nodes down;count(max by (node) (cabi_hyperv_cluster_node_up) == 0) or vector(0);1;1;down;{L};\n'
    f'Hyper-V CSV free (lowest);min(cabi_hyperv_csv_free_bytes / cabi_hyperv_csv_size_bytes) * 100;15;7;up;{L};%\n'
    f'Hyper-V replicas not healthy;count(max by (vm) (cabi_hyperv_replication_ok{{mode="Primary"}}) == 0) or vector(0);1;1;down;{L};\n'
    f'Hyper-V longest replica lag;max(time() - max by (vm) (cabi_hyperv_replication_last_timestamp)) / 60;30;60;down;{L};m\n'
    f'Hyper-V checkpoint / VM issues;(count((time() - cabi_hyperv_vm_checkpoint_oldest_timestamp) > 7*86400) or vector(0)) + (sum(cabi_hyperv_vm_orphan_avhdx) or vector(0)) + (count(cabi_hyperv_vm_heartbeat == 0) or vector(0));1;3;down;{L};\n')

changed = []
s = open(D).read()
if "cabi_hyperv_" in s:
    print(f"{D}: already has the Hyper-V tiles - skipped")
else:
    m = list(re.finditer(r"(?m)^Open helpdesk tickets;", s))
    if len(m) != 1:
        sys.exit(f"{D}: could not find the 'Open helpdesk tickets;' key-number line exactly once - nothing changed")
    s = s[:m[0].start()] + TILES + s[m[0].start():]
    shutil.copy(D, D + ".bak-hyperv"); open(D, "w").write(s); changed.append(D)
    print(f"{D}: added 5 Hyper-V key-number tiles (backup {D}.bak-hyperv)")

a = open(A).read()
old = '|Vcd|Iomart).*"),'
if "Iomart|HyperV" in a:
    print(f"{A}: Hyper-V already in the Storage & VMware area - skipped")
elif a.count(old) != 1:
    sys.exit(f"{A}: could not find the Storage & VMware area pattern exactly once - stopped (digest change above is kept)")
else:
    shutil.copy(A, A + ".bak-hyperv"); open(A, "w").write(a.replace(old, '|Vcd|Iomart|HyperV|Hyperv).*"),')); changed.append(A)
    print(f"{A}: HyperV* alerts now count in the Storage & VMware area (backup {A}.bak-hyperv)")

print("""
Next:
  bash -n {d} && {d} --dry-run | grep -iE 'hyper-v|ACTION|CHECK|ALL CLEAR' | head -20
  cd {h} && python3 alert_areas.py --apply
  kubectl -n monitoring create configmap noc-digest-script --from-file=noc-digest.sh={d} --dry-run=client -o yaml | kubectl apply -f -
Rollback:
  cp {d}.bak-hyperv {d}; cp {a}.bak-hyperv {a}; then the same two apply commands.""".format(d=D, a=A, h=os.path.dirname(A)))

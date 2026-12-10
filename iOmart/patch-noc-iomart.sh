#!/usr/bin/env bash
# Adds iOmart (VCD) and FortiAP to the NOC dashboard and the NOC morning digest.
#  build_noc.py  : FortiAP* and iOmart edge/IPsec alerts count under "Network" (they were falling into "Other" / "Storage & VMware").
#                  Other VMwareVcd* alerts stay under "Storage & VMware"; VMwareVcdCollectorDown under "Monitoring feeds".
#  noc-digest.sh : "Where" column shows the VM / AP / edge / circuit / storage policy for these alerts,
#                  and 4 new Key numbers: FortiAPs not connected, iOmart VMs powered off, iOmart storage used, iOmart failed tasks (24h).
# Usage (on kubernetes-master-01):  ./patch-noc-iomart.sh            dry run - shows what would change
#                                   ./patch-noc-iomart.sh --apply    backs up, edits, applies the rule, re-imports the NOC, updates the digest ConfigMap
set -euo pipefail
APPLY=${1:-}
NOC=$(find ~ -name build_noc.py -not -path '*/backup/*' 2>/dev/null | head -1)
DIG=$(find ~ -name noc-digest.sh -not -path '*/backup/*' 2>/dev/null | head -1)
[ -n "$DIG" ] || { echo "Could not find noc-digest.sh under ~"; exit 1; }
if [ -z "$NOC" ]; then   # build_noc.py lives on the PC (C:\scripts\NOC) - the NOC part is done there; just patch the digest here
  echo "build_noc.py not on this server - NOC dashboard part skipped (use the updated noc-dashboard.json / cabi-noc-rules.yaml from C:\scripts\NOC)"
  NOC=/tmp/no-build-noc.py; echo '# placeholder' > "$NOC"; NOC_SKIP=1
fi
echo "build_noc.py : $NOC"; echo "noc-digest.sh: $DIG"
TS=$(date +%Y%m%d-%H%M); BK=~/grafana-guides/backup; mkdir -p "$BK"
if [ "$APPLY" = "--apply" ]; then [ -n "${NOC_SKIP:-}" ] || cp "$NOC" "$BK/build_noc.py-$TS"; cp "$DIG" "$BK/noc-digest.sh-$TS"; echo "Backups in $BK (*-$TS)"; fi
python3 - "$NOC" "$DIG" "$APPLY" <<'PY'
import sys
noc, dig, apply = sys.argv[1], sys.argv[2], sys.argv[3] == "--apply"
def edit(path, pairs):
    if path.startswith("/tmp/no-build-noc"): return
    s = open(path).read(); new = s; done = []
    for old, rep, label, marker in pairs:
        if marker in new: done.append(f"  already done: {label}"); continue
        if old not in new: sys.exit(f"{path}: could not find the text for '{label}' - file differs from the version I patched; nothing changed")
        new = new.replace(old, rep); done.append(f"  will change : {label}")
    print(path); print("\n".join(done))
    if apply and new != s: open(path, "w").write(new)
    return new != s
NET_OLD = '(WUG|Wug|WhatsUp|Whatsup|FortiGate|FortiSwitch).*'
NET_NEW = '(WUG|Wug|WhatsUp|Whatsup|FortiGate|FortiSwitch|FortiAP|VMwareVcdEdge|VMwareVcdIpsec).*'
c1 = edit(noc, [(NET_OLD, NET_NEW, "Network area also takes FortiAP* and iOmart edge/IPsec alerts", "FortiAP|VMwareVcdEdge")])
W_OLD = 'where: ($l.hostname // $l.host // $l.server // $l.dc // $l.switch // $l.site //'
W_NEW = 'where: ($l.hostname // $l.host // $l.server // $l.vm // $l.ap // $l.edge // $l.circuit // $l.policy // $l.dc // $l.switch // $l.site //'
K_OLD = 'Site VPNs down;count(fortigate_ipsec_tunnel_up{job="fortigate"} == 0) or vector(0);1;1;down;cabi-network-hq;\n'
K_NEW = K_OLD + ('FortiAPs not connected;count(fortigate_ap_up{job="fortigate",ap=~"AP-.*"} == 0) or vector(0);1;3;down;cabi-network-map;\n'
                 'iOmart VMs powered off;count(vcd_vm_powered_on{job="vcd"} == 0) or vector(0);1;3;down;cabi-iomart-vcd;\n'
                 'iOmart storage used;max(100 * vcd_storage_policy_used_mb{job="vcd"} / (vcd_storage_policy_limit_mb{job="vcd"} > 0));75;85;down;cabi-iomart-vcd;%\n'
                 'iOmart failed tasks (24h);max(vcd_tasks_failed_24h{job="vcd"}) or vector(0);1;5;down;cabi-iomart-vcd;\n')
c2 = edit(dig, [(W_OLD, W_NEW, "'Where' column shows VM / AP / edge / circuit / policy", "$l.vm // $l.ap"),
                (K_OLD, K_NEW, "Key numbers: FortiAPs not connected, iOmart VMs off, iOmart storage, iOmart failed tasks", "iOmart VMs powered off")])
PY
[ "$APPLY" = "--apply" ] || { echo; echo "Dry run - nothing changed. Run again with --apply."; exit 0; }
echo "== NOC rule + dashboard"
[ -n "${NOC_SKIP:-}" ] || ( cd "$(dirname "$NOC")" && python3 build_noc.py && kubectl apply -f cabi-noc-rules.yaml )
source ~/.config/cabi/grafana.env
FOLDER=$(curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" https://internal-grafana.cabi.org/api/dashboards/uid/cabi-noc | jq -r '.meta.folderTitle // empty')
[ -n "${NOC_SKIP:-}" ] || ~/scripts/import-dashboard.sh "$(dirname "$NOC")/noc-dashboard.json" "${FOLDER:-General}"
echo "== NOC digest"
kubectl -n monitoring create configmap noc-digest-script --from-file=noc-digest.sh="$DIG" --dry-run=client -o yaml | kubectl apply -f -
echo; echo "Done. Preview tomorrow's email:  bash $DIG --dry-run | sed -n '/Key numbers/,/estate/p'"

#!/usr/bin/env bash
# Switches every CABI monitoring email to Arial (Dec 2026):
#   - instant alert emails (Alertmanager template in ~/prom-stack-email.yaml -> helm upgrade)
#   - NOC morning digest (noc-digest.sh) and the 08:05 alert digest (alert-digest.sh) -> their ConfigMaps
# Outlook does not pass the outer font down into tables, so Arial is put on every element's style.
# Backs up each file first. Safe to run twice.   ./fonts-arial.sh
set -euo pipefail
NS=monitoring; TS=$(date +%Y%m%d-%H%M)
FIX='# Arial everywhere: Outlook does not pass the outer font down into tables, so put it on every element'
SEDX='s/font-family:Segoe UI,Arial,sans-serif;//g; s/style="/style="font-family:Arial,Helvetica,sans-serif;/g'

# ---- 1. digest scripts: add the Arial pass just before the email is written / dry-run printed
for name in noc-digest.sh alert-digest.sh; do
  f=$(find ~ -name "$name" -not -path '*/.*' -not -name '*.bak*' 2>/dev/null | head -1)
  [ -n "$f" ] || { echo "SKIP $name: not found under ~"; continue; }
  if grep -q 'Arial everywhere' "$f"; then echo "$name: already Arial ($f)"
  else
    cp "$f" "$f.bak-$TS"
    python3 - "$f" "$FIX" "$SEDX" <<'EOF'
import sys, re
p, fix, sedx = sys.argv[1:4]; L = open(p).read().split('\n')
idx = [i for i, l in enumerate(L) if re.match(r'\s*if \[ "\$MODE" = "--dry-run" \]; then', l)]
if len(idx) != 1: sys.exit(f'{p}: could not find the dry-run line (found {len(idx)}) - nothing changed')
i = idx[0]; ind = L[i][:len(L[i]) - len(L[i].lstrip())]
L[i:i] = [ind + fix, ind + f"sed -i '{sedx}' \"$T/body.html\""]
open(p, 'w').write('\n'.join(L))
EOF
    bash -n "$f" && echo "$name: patched ($f, backup $f.bak-$TS)"
  fi
  # update whichever ConfigMap carries this script (other keys kept)
  for cm in $(kubectl -n $NS get cm -o json | jq -r --arg k "$name" '.items[] | select(.data[$k] != null) | .metadata.name'); do
    kubectl -n $NS get cm "$cm" -o json | jq --arg k "$name" --rawfile v "$f" '.data[$k] = $v | del(.metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .metadata.managedFields, .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"])' \
      | kubectl apply -f - >/dev/null && echo "  ConfigMap $cm updated"
  done
done

# ---- 2. instant alert emails (Alertmanager template)
F=~/prom-stack-email.yaml
if grep -q 'style="font-family:Arial,Helvetica' "$F"; then echo "alert emails: already Arial"
else
  cp "$F" "$F.bak-$TS"
  python3 - "$F" <<'EOF'
import sys
p = sys.argv[1]; s = open(p).read()
a, b = s.find('  templateFiles:'), s.find('\n  config:')
if a < 0 or b < a: sys.exit('templateFiles / config not found - nothing changed')
t = s[a:b].replace('font-family:Segoe UI,Arial,sans-serif;', '').replace('style="', 'style="font-family:Arial,Helvetica,sans-serif;')
open(p, 'w').write(s[:a] + t + s[b:])
EOF
  python3 -c "import yaml; yaml.safe_load(open('$F'))" && echo "alert emails: template patched (backup $F.bak-$TS)"
  helm upgrade prom-stack prometheus-community/kube-prometheus-stack -n $NS --version 82.10.3 --reuse-values -f "$F" >/dev/null && echo "  helm upgrade done"
fi
echo "Done. Next digests / alert emails will be Arial."

#!/usr/bin/env bash
# SOC hub go-live (run on kubernetes-master-01). Dry run by default; --apply to do it.
#  1. Links  : SOC digest, NOC digest, 08:05 alert digest and the alert-email template point at SOC hub tabs instead of the old dashboards
#  2. Archive: the 13 old security dashboards + old SOC move to folder "Archive" (still openable; the hub reads its snapshots, not them)
#  3. Remove : the two trial copies - SOC V2 Test (ad8tblq) and the stitched SOC v2 (cabi-soc-v2) - asks first
set -euo pipefail
APPLY=${1:-}; NS=monitoring; HUB=cabi-hub-soc
set -a; . ~/.config/cabi/grafana.env; set +a
G=https://internal-grafana.cabi.org; H="Authorization: Bearer $GRAFANA_TOKEN"
declare -A TAB=([cabi-soc]=overview [cabi-ms-security]=microsoft [cabi-tv1]=endpoints [cabi-forticlient]=endpoints
  [cabi-fortianalyzer]=network-threats [cabi-security-map]=network-threats [cabi-nessus]=vulnerabilities [cabi-kev]=vulnerabilities
  [cabi-failed-logins]=identity [cabi-entra-credentials]=identity [cabi-email-security]=email [cabi-heimdal]=patching
  [cabi-cyber-essentials]=cyber-essentials)

echo "== 1. Links"
FILES=$(ls ~/prom-stack-email.yaml 2>/dev/null; find ~ -name soc-digest.sh -o -name noc-digest.sh -o -name alert-digest.sh | grep -v '/\.' | grep -v '\.bak')
MAP=$(for k in "${!TAB[@]}"; do echo "$k=$HUB?dtab=${TAB[$k]}"; done)
for f in $FILES; do
  python3 - "$f" "$APPLY" "$MAP" <<'EOF'
import re, sys, shutil, time
f, apply, mp = sys.argv[1], sys.argv[2] == "--apply", dict(l.split("=", 1) for l in sys.argv[3].split("\n") if l)
s = open(f).read(); n = 0
def sub(m):
    global n; n += 1; return mp[m.group(1)]
pat = re.compile(r"(?<![A-Za-z0-9_-])(" + "|".join(sorted(map(re.escape, mp), key=len, reverse=True)) + r")(?![A-Za-z0-9_-])")
new = pat.sub(sub, s)
print(f"  {f}: {n} link(s)" + ("" if n else " - nothing to change"))
if apply and n:
    shutil.copy2(f, f + ".bak-" + time.strftime("%Y%m%d-%H%M")); open(f, "w").write(new)
EOF
done
if [ "$APPLY" = --apply ]; then
  for name in soc-digest.sh noc-digest.sh alert-digest.sh; do
    f=$(find ~ -name "$name" -not -path '*/.*' | grep -v '\.bak' | head -1); [ -n "$f" ] || continue
    for cm in $(kubectl -n $NS get cm -o json | jq -r --arg k "$name" '.items[] | select(.data[$k] != null) | .metadata.name'); do
      kubectl -n $NS get cm "$cm" -o json | jq --arg k "$name" --rawfile v "$f" '.data[$k] = $v | del(.metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .metadata.managedFields, .metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"])' \
        | kubectl apply -f - >/dev/null && echo "  ConfigMap $cm updated"
    done
  done
  helm upgrade prom-stack prometheus-community/kube-prometheus-stack -n $NS --version 82.10.3 --reuse-values -f ~/prom-stack-email.yaml >/dev/null && echo "  alert emails updated (prom-stack)"
fi

echo "== 2. Archive"
AF=$(curl -s -H "$H" "$G/api/folders?limit=1000" | jq -r '.[] | select(.title=="Archive") | .uid')
if [ -z "$AF" ] && [ "$APPLY" = --apply ]; then
  AF=$(curl -s -H "$H" -H 'Content-Type: application/json' -X POST "$G/api/folders" -d '{"title":"Archive"}' | jq -r .uid); echo "  folder Archive created"
fi
for u in "${!TAB[@]}"; do
  d=$(curl -s -H "$H" "$G/api/dashboards/uid/$u"); t=$(jq -r '.dashboard.title // empty' <<<"$d")
  [ -n "$t" ] || { echo "  $u: not found"; continue; }
  if [ "$APPLY" = --apply ]; then
    jq --arg f "$AF" '{dashboard: .dashboard, folderUid: $f, overwrite: true, message: "Archived - now a tab of the SOC hub"}' <<<"$d" \
      | curl -s -H "$H" -H 'Content-Type: application/json' -X POST "$G/api/dashboards/db" -d @- | jq -r '"  archived: '"$t"' -> " + (.status // .message)'
  else echo "  would archive: $t ($u) -> SOC hub tab ${TAB[$u]}"; fi
done

echo "== 3. Trial copies"
for u in ad8tblq cabi-soc-v2; do
  t=$(curl -s -H "$H" "$G/api/dashboards/uid/$u" | jq -r '.dashboard.title // empty'); [ -n "$t" ] || { echo "  $u: already gone"; continue; }
  if [ "$APPLY" = --apply ]; then
    read -r -p "  Delete '$t' ($u)? A copy is in ~/grafana-dashboards-backup-*.tgz. [y/N] " a
    [[ $a =~ ^[Yy] ]] && curl -s -H "$H" -X DELETE "$G/api/dashboards/uid/$u" | jq -r '"  " + (.message // .title // "deleted")'
  else echo "  would delete (asks first): $t ($u)"; fi
done
[ "$APPLY" = --apply ] || echo "Dry run - nothing changed. Run again with --apply."

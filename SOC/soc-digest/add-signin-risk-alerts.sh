#!/usr/bin/env bash
# Immediate security emails for unusual sign-ins. Run on kubernetes-master-01 as its, AFTER add-signin-risks.py --apply.
#   bash add-signin-risk-alerts.sh            dry run: server-side validation + what would fire right now
#   bash add-signin-risk-alerts.sh --apply    apply the alert rules, and tell the SOC digest these alerts are detailed in 2c/2d
# Rollback: kubectl -n monitoring delete prometheusrule cabi-signin-risk-alerts   (and the digest backup printed below)
set -euo pipefail
cd "$(dirname "$0")"; F=signin-risk-alerts.yaml; D=~/admintools; mkdir -p "$D"
kubectl apply --dry-run=server -f "$F"
P=http://127.0.0.1:19090
kubectl -n monitoring port-forward svc/prom-stack-kube-prometheus-prometheus 19090:9090 >/dev/null 2>&1 & PF=$!; trap 'kill $PF 2>/dev/null' EXIT; sleep 3
echo "== What would fire right now"
for e in 'max by (user, tool, result, country) (login_admintool_unusual{job="logins"}) > time() - 7200' \
         'max by (kind, user, country) (login_ident_flag{job="logins"}) > time() - 7200' \
         'max by (app, reason) (login_ident_app_failures_24h{job="logins",reason!="other"}) >= 10' \
         'max by (section) (login_section_ok{job="logins",section=~"identity|admintools"})'; do
  curl -s "$P/api/v1/query" --data-urlencode "query=$e" | jq -r --arg e "$e" '"  \($e | split(" (")[0] | .[0:20])...: \(.data.result | length) series" , (.data.result[:8][] | "     \(.metric | to_entries | map("\(.key)=\(.value)") | join("  "))  value=\(.value[1])")'
done
[ "${1:-}" = --apply ] || { echo "DRY RUN - nothing applied. Run again with --apply."; exit 0; }
kubectl apply -f "$F"
# SOC digest: list these alerts once ("Also firing - detail in 2c/2d") instead of repeating them in section 3
CUR=$(kubectl -n monitoring get configmap soc-digest-script -o jsonpath='{.data.soc-digest\.sh}')
OLD='elif test("^AdminTool") then "2c. Admin portals and PowerShell"'
NEW='elif test("^LoginAdminTool") then "2c. Admin portals and PowerShell" elif test("^LoginRisk|^EntraAppCredentialBroken") then "2d. Other sign-in risks"'
if grep -qF "$NEW" <<<"$CUR"; then echo "digest: already maps these alerts"
elif grep -qF "$OLD" <<<"$CUR"; then
  B="$D/soc-digest-script-before-alerts-$(date +%Y%m%d-%H%M).yaml"; kubectl -n monitoring get configmap soc-digest-script -o yaml > "$B"
  python3 -c 'import sys; s=open(sys.argv[1]).read(); open(sys.argv[2],"w").write(s.replace(sys.argv[3], sys.argv[4], 1))' /dev/stdin "$D/soc-digest.sh" "$OLD" "$NEW" <<<"$CUR"
  bash -n "$D/soc-digest.sh"
  kubectl -n monitoring create configmap soc-digest-script --from-file=soc-digest.sh="$D/soc-digest.sh" --dry-run=client -o yaml | kubectl apply -f -
  echo "  digest backup: $B   rollback: kubectl apply -f $B"
else echo "digest: section 2c mapping not found - run add-signin-risks.py --apply first (alerts are applied anyway)"; fi
sleep 70
echo "== Rules loaded in Prometheus"
curl -s "$P/api/v1/rules?type=alert" | jq -r '.data.groups[] | select(.name=="cabi.signin.risk") | .rules[] | "  \(.name): \(.state) (\(.health))"'

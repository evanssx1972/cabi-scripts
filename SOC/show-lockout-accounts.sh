#!/usr/bin/env bash
# READ-ONLY: which Entra ID accounts are being locked out / blocked, from the failed-logins collector (job=logins).
# Run on kubernetes-master-01 as its:   bash show-lockout-accounts.sh [hours, default 24]
set -uo pipefail
H=${1:-24}
set -a; source ~/.config/cabi/grafana.env; set +a
P="${GRAFANA_URL:-https://internal-grafana.cabi.org}/api/datasources/proxy/uid/PBFA97CFB590B2093/api/v1/query"
R=$(curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" "$P" --data-urlencode \
  "query=login_recent_failure{job=\"logins\",source=\"Entra ID\",category=\"Locked out / malicious IP blocked\"} > time() - $H*3600")
echo "== Accounts blocked in the last $H hours (Entra ID, locked out / malicious IP) - most first"
jq -r '.data.result | group_by(.metric.user)[] | [length, .[0].metric.user,
   ([.[].metric.country] | unique | join(",")), ([.[].metric.ip] | unique | length),
   ([.[].value[1]|tonumber] | max | strftime("%a %d %b %H:%M UTC")), ([.[].metric.device] | unique | join(", "))] | @tsv' <<<"$R" \
 | sort -rn | (echo -e "BLOCKS\tACCOUNT\tCOUNTRIES\tIPS\tLAST\tAPPS"; cat) | column -t -s $'\t'
echo
echo "== Each block, newest first"
jq -r '.data.result | sort_by(-(.value[1]|tonumber))[] | [(.value[1]|tonumber|strftime("%d %b %H:%M")), .metric.user, .metric.ip, .metric.country, .metric.device] | @tsv' <<<"$R" \
 | (echo -e "WHEN(UTC)\tACCOUNT\tIP\tCOUNTRY\tAPP"; cat) | column -t -s $'\t' | head -60
echo
echo "Note: the collector keeps the newest 100 failures per type, so a very busy day may be cut short."

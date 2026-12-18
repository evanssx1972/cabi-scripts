#!/usr/bin/env bash
# READ-ONLY: what Veeam says about the job(s) that back up a server. Run on kubernetes-master-01 as its.
#   bash veeam-job-for.sh uk-sql1
set -uo pipefail
S=${1:-uk-sql1}
set -a; source ~/.config/cabi/grafana.env; set +a
P="${GRAFANA_URL:-https://internal-grafana.cabi.org}/api/datasources/proxy/uid/PBFA97CFB590B2093/api/v1/query"
q() { curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" --data-urlencode "query=$1" "$P"; }
echo "== Veeam series mentioning '$S' (any label), latest value"
q "{job=\"veeam\"}" | jq -r --arg s "$S" '.data.result[] | select(.metric | tostring | ascii_downcase | contains($s|ascii_downcase)) |
  "\(.metric.__name__)  \(.metric | del(.__name__,.job,.instance,.exported_job) | to_entries | map("\(.key)=\(.value)") | join(" "))  = \(.value[1])"' | sort | head -40
echo
echo "== All Veeam jobs: latest result (0 ok, 1 warning, 2 failed) - failed/warning first"
q '{job="veeam",__name__=~"veeam_job_(last_)?result"}' | jq -r '.data.result[] | "\(.value[1])  \(.metric.name // .metric.job_name // .metric.veeam_job // (.metric|tostring))"' | sort -r | head -30

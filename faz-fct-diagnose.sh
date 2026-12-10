#!/usr/bin/env bash
# Read-only: why does the FortiClient dashboard only show a few endpoints?
# Shows per log type how many logs FAZ has (24h), how many different endpoints are in them,
# what the time fields look like, and the FAZ endpoint list (UEBA) if available.
#   cd ~/scripts && ./faz-fct-diagnose.sh
set -uo pipefail
. "$HOME/.config/cabi/faz.env"
read -r -a COPTS <<<"${FAZ_CURL_OPTS:--k}"
A=${1:-FortiClient8}
rpc() { curl -s "${COPTS[@]}" --max-time 120 -H @<(printf 'Authorization: Bearer %s\n' "$FAZ_API_KEY") \
          -H "Content-Type: application/json" -X POST "$FAZ_URL/jsonrpc" -d "$1"; }
S=$(date -d '24 hours ago' '+%Y-%m-%d %H:%M:%S'); E=$(date '+%Y-%m-%d %H:%M:%S')

for LT in fct-event fct-netscan fct-traffic; do
  R=$(rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch" --arg lt "$LT" --arg s "$S" --arg e "$E" \
      '{jsonrpc:"2.0",id:1,method:"add",params:[{url:$u,apiver:3,logtype:$lt,device:[{devid:"All_FortiClient"}],"time-order":"desc","time-range":{start:$s,end:$e},filter:""}]}')")
  TID=$(jq -r '.result.tid // empty' <<<"$R"); [ -n "$TID" ] || { echo "$LT: start failed $(jq -c . <<<"$R" | head -c 200)"; continue; }
  for i in $(seq 1 45); do
    G=$(rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch/$TID" '{jsonrpc:"2.0",id:2,method:"get",params:[{url:$u,apiver:3,offset:0,limit:1000}]}')")
    [ "$(jq -r '.result.percentage // 0' <<<"$G")" = 100 ] && break; sleep 2
  done
  echo "================ $LT"
  echo "total logs in 24h : $(jq -r '.result."total-count" // "?"' <<<"$G")"
  echo "endpoints in newest 1000 logs: $(jq '[.result.data[]? | (.hostname // .devname // .fctuid // .uid // "")] | unique | length' <<<"$G")"
  echo "time fields (first record):"; jq -c '.result.data[0]? // {} | {itime, dtime, eventtime, date, time, "tz"}' <<<"$G"
  echo "fields that name the endpoint:"; jq -c '.result.data[0]? // {} | with_entries(select(.key | test("host|dev|uid|user|ip|ems|serial")))' <<<"$G" | head -c 600; echo
done

echo "================ FAZ endpoint list (UEBA / Asset Identity Center)"
for U in "/ueba/adom/$A/endpoints" "/ueba/adom/$A/endpoints/stats"; do
  R=$(rpc "$(jq -cn --arg u "$U" '{jsonrpc:"2.0",id:9,method:"get",params:[{url:$u,apiver:3,limit:5}]}')")
  echo "$U -> $(jq -c '{status: (.result.status // .error // null), count: (.result."total-count" // (.result.data|length?) // null), sample: (.result.data[0]? // null)}' <<<"$R" 2>/dev/null | head -c 500)"
done
echo "================ FortiClient devices registered in ADOM $A"
rpc "$(jq -cn --arg u "/dvmdb/adom/$A/device" '{id:1,method:"get",session:null,params:[{url:$u,fields:["name","sn","platform_str"]}]}')" | jq -c '.result[0].data[]? | {name, sn, platform_str}'

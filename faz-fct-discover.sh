#!/usr/bin/env bash
# One-off discovery: what FortiClient logs does FortiAnalyzer hold, and what fields do they have?
# Read-only (log search). Uses ~/.config/cabi/faz.env.   Run:  ./faz-fct-discover.sh
set -uo pipefail
. "$HOME/.config/cabi/faz.env"
read -r -a COPTS <<<"${FAZ_CURL_OPTS:--k}"
rpc() { curl -s "${COPTS[@]}" --max-time 120 -H @<(printf 'Authorization: Bearer %s\n' "$FAZ_API_KEY") \
          -H "Content-Type: application/json" -X POST "$FAZ_URL/jsonrpc" -d "$1"; }
S=$(date -d '24 hours ago' '+%Y-%m-%d %H:%M:%S'); E=$(date '+%Y-%m-%d %H:%M:%S')

for A in FortiClient8 FortiClient; do
  echo "################ ADOM $A"
  echo "== devices"; rpc "$(jq -cn --arg u "/dvmdb/adom/$A/device" '{id:1,method:"get",session:null,params:[{url:$u,fields:["name","sn","platform_str","os_ver"]}]}')" | jq -c '.result[0].data[]? | {name, sn, platform_str}'
  for LT in fct-event fct-traffic fct-netscan event traffic; do
    for DEV in All_FortiClient All_Device; do
      R=$(rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch" --arg lt "$LT" --arg d "$DEV" --arg s "$S" --arg e "$E" \
          '{jsonrpc:"2.0",id:1,method:"add",params:[{url:$u,apiver:3,logtype:$lt,device:[{devid:$d}],"time-order":"desc","time-range":{start:$s,end:$e},filter:""}]}')")
      TID=$(jq -r '.result.tid // empty' <<<"$R")
      if [ -z "$TID" ]; then printf '%-12s %-16s start failed: %s\n' "$LT" "$DEV" "$(jq -c '.error // .result' <<<"$R" | head -c 160)"; continue; fi
      for i in $(seq 1 20); do
        G=$(rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch/$TID" '{jsonrpc:"2.0",id:2,method:"get",params:[{url:$u,apiver:3,offset:0,limit:2}]}')")
        P=$(jq -r '.result."percentage" // .result.percentage // 0' <<<"$G"); [ "$P" = 100 ] && break; sleep 2
      done
      printf '%-12s %-16s total=%s pct=%s\n' "$LT" "$DEV" "$(jq -r '.result."total-count" // .result.total_lines // "?"' <<<"$G")" "$P"
      jq -c '.result.data[0]? // empty | with_entries(select(.key | test("^(devid|devname|hostname|fctver|os|osversion|user|uid|fctuid|type|subtype|level|msg|action|virus|vulnname|vulnid|vulnseverity|vulncat|severity|url|catdesc|eventtype|logdesc|ems_serial|tags|srcip|deviceip)$")))' <<<"$G" | head -c 900; echo
      break   # first device selector that works is enough
    done
  done
done

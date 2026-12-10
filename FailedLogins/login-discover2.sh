#!/usr/bin/env bash
# login-discover2.sh - second read-only probe: AD metric labels + targeted FortiGate auth-failure searches. Counts only, no names/IPs.
set -uo pipefail
E=${CABI_ENV_DIR:-$HOME/.config/cabi}; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
PROM="http://$(kubectl -n monitoring get svc prom-stack-kube-prometheus-prometheus -o jsonpath='{.spec.clusterIP}'):9090"
echo "########## AD metrics (label names, series counts, value ranges - no label values)"
for m in addc_auth_failures_total addc_recent_failed_logons addc_recent_lockouts; do
  curl -s --max-time 30 "$PROM/api/v1/query" --data-urlencode "query=$m" | jq -r --arg m "$m" '
    .data.result as $r | "  \($m): \($r|length) series; labels: \([$r[].metric | keys[]] | unique | join(","))  values \([$r[].value[1]|tonumber] | min)..\([$r[].value[1]|tonumber] | max)"'
done
curl -s --max-time 30 "$PROM/api/v1/query" --data-urlencode 'query=count by (type, dc) (addc_auth_failures_total)' | jq -r '"  addc_auth_failures_total types: \([.data.result[].metric.type] | unique | join(","))  DCs: \([.data.result[].metric.dc] | unique | length)"'
for l in reason status source_type logon_type type kind; do
  v=$(curl -s --max-time 30 "$PROM/api/v1/query" --data-urlencode "query=count by ($l) (addc_recent_failed_logons)" | jq -r '[.data.result[].metric | to_entries[].value] | unique | .[0:15] | join(" | ")')
  [ -n "$v" ] && echo "  addc_recent_failed_logons $l values: $v"
done
curl -s --max-time 30 "$PROM/api/v1/query" --data-urlencode 'query=addc_collector_last_run_timestamp_seconds' | jq -r '"  AD collector runs on: \([.data.result[].metric.dc] | unique | join(","))"'

echo; echo "########## FortiGate auth failures in FortiAnalyzer (last 24h, both sites)"
. "$E/faz.env"; read -r -a COPTS <<<"${FAZ_CURL_OPTS:--k}"
rpc() { curl -s "${COPTS[@]}" --max-time 120 -H "Authorization: Bearer $FAZ_API_KEY" -H "Content-Type: application/json" -X POST "$FAZ_URL/jsonrpc" -d "$1"; }
export TZ=${FAZ_TZ:-Europe/London}; S=$(date -d '24 hours ago' '+%Y-%m-%d %H:%M:%S'); EN=$(date '+%Y-%m-%d %H:%M:%S')
A=${FAZ_LOGIN_ADOM:-root}
for F in 'logdesc=="Admin login failed"' 'subtype=="user"' 'logdesc~"XAuth"' 'logdesc~"auth"' 'subtype=="vpn" and status=="negotiate_error"' 'subtype=="vpn" and status=="failure"' 'logdesc~"login"' 'logdesc~"Login"'; do
  R=$(rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch" --arg s "$S" --arg e "$EN" --arg f "$F" \
     '{jsonrpc:"2.0",id:1,method:"add",params:[{url:$u,apiver:3,logtype:"event",device:[{devid:"All_FortiGate"}],"time-order":"desc","time-range":{start:$s,end:$e},filter:$f}]}')")
  TID=$(jq -r '.result.tid // empty' <<<"$R")
  [ -n "$TID" ] || { echo "  $F: could not start: $(jq -c '.error // .result' <<<"$R" | head -c 200)"; continue; }
  P=0; for i in $(seq 1 45); do G=$(rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch/$TID" '{jsonrpc:"2.0",id:2,method:"get",params:[{url:$u,apiver:3,offset:0,limit:1}]}')")
    P=$(jq -r '.result.percentage // 0' <<<"$G"); [ "$P" = 100 ] && break; sleep 2; done
  TOT=$(jq -r '.result."total-count" // 0' <<<"$G"); echo "  $F: $TOT events"
  : > "$T/f.jsonl"; off=0
  while [ "$off" -lt "$TOT" ] && [ "$off" -lt 20000 ]; do
    rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch/$TID" --argjson o "$off" '{jsonrpc:"2.0",id:3,method:"get",params:[{url:$u,apiver:3,offset:$o,limit:1000}]}')" | jq -c '.result.data[]?' > "$T/p.jsonl"
    n=$(wc -l < "$T/p.jsonl"); cat "$T/p.jsonl" >> "$T/f.jsonl"; [ "$n" -gt 0 ] || break; off=$((off+n)); done
  [ -s "$T/f.jsonl" ] || continue
  echo "    read $(wc -l < "$T/f.jsonl") rows (page size $n)"
  jq -rs 'group_by([.devname, .subtype, .logdesc, .action, .status, (.reason // "" | .[0:60])]) | map({k: "\(.[0].devname) | \(.[0].subtype) | \(.[0].logdesc) | action=\(.[0].action // "") | status=\(.[0].status // "") | reason=\(.[0].reason // "" | .[0:60])", n: length}) | sort_by(-.n) | .[0:15][] | "      \(.n)\t\(.k)"' "$T/f.jsonl"
  jq -rs '"      distinct users: \([.[] | (.user // .xauthuser // .dstuser // empty)] | unique | length)  distinct source IPs: \([.[] | (.remip // .srcip // empty)] | unique | length)  countries: \([.[] | .srccountry // empty] | unique | .[0:12] | join(","))"' "$T/f.jsonl"
done
echo "== done"

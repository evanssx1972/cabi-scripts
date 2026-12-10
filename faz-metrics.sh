#!/usr/bin/env bash
# FortiAnalyzer (HQ-FAZ1, v8.0) Event Management alerts from FortiGates / FortiClient -> Pushgateway (job="fortianalyzer").
# Read-only REST API admin "svc-grafana" (profile Grafana-RO), API key auth. Nothing is changed in FortiAnalyzer.
# Credentials file (faz.env):
#   FAZ_URL=https://HQ-FAZ1.cabi.org
#   FAZ_API_KEY='...'
#   FAZ_ADOMS="root FortiClient FortiClient8"
#   FAZ_CURL_OPTS=-k
#   ~/scripts/faz-metrics.sh --dry-run
# Runs as CronJob monitoring/faz-collector every 15 minutes. The API admin's trusted hosts must include the Kubernetes nodes.
set -uo pipefail
umask 077
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/faz.env"
MODE=${1:-}
read -r -a COPTS <<<"${FAZ_CURL_OPTS:--k}"
ADOMS=${FAZ_ADOMS:-root}
PG="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}'):9091}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
warn() { echo "$(date -u +%FT%T) WARNING: $*" >&2; }
# key goes in a header read from a file handle, so it never appears in the process list
rpc() { local c; c=$(curl -s "${COPTS[@]}" --max-time 120 -o "$T/rpc.out" -w '%{http_code}' -H @<(printf 'Authorization: Bearer %s\n' "$FAZ_API_KEY") \
          -H "Content-Type: application/json" -X POST "$FAZ_URL/jsonrpc" -d "$1" 2>"$T/rpc.err")
        [ "$c" = 200 ] || echo "{\"error\":{\"http\":\"$c\",\"curl\":\"$(head -c 120 "$T/rpc.err" | tr -d '"\n')\",\"body\":\"$(head -c 120 "$T/rpc.out" | tr -d '"\n')\"}}" > "$T/rpc.out"
        cat "$T/rpc.out"; }

OK=1; : > "$T/alerts.jsonl"; : > "$T/devices.jsonl"
S7=$(date -d '7 days ago' '+%Y-%m-%d %H:%M:%S'); NOW=$(date '+%Y-%m-%d %H:%M:%S')
for A in $ADOMS; do
  off=0; LIM=2000
  while [ "$off" -lt 30000 ]; do
    body=$(jq -cn --arg u "/eventmgmt/adom/$A/alerts" --arg s "$S7" --arg e "$NOW" --argjson o "$off" --argjson l "$LIM" \
      '{jsonrpc:"2.0",id:1,method:"get",session:null,params:[{url:$u,apiver:3,limit:$l,offset:$o,"time-range":{start:$s,end:$e}}]}')
    rpc "$body" > "$T/r.json"
    if ! jq -e '.result.data' "$T/r.json" >/dev/null 2>&1; then
      warn "alert query failed for ADOM $A: $(jq -c '.error // .result.status // .' "$T/r.json" 2>/dev/null | head -c 200)"; OK=0; break; fi
    n=$(jq '.result.data | length' "$T/r.json")
    jq -c --arg a "$A" '.result.data[] | {adom: $a, t: (.alerttime | tonumber? // 0), sev: (.severity // "unknown"), handler: (.triggername // ""),
        subject: (.subject // ""), device: (.devname // ""), devtype: (.devtype // ""), ep: (.epname // ""), user: (.euname // ""),
        epip: (.epip // ""), cat: (.alert_category // ""), etype: (.eventtype // ""), id: (.alertid // ""),
        open: ((.resolution // "Open") == "Open" and (.ackflag // "no") == "no")}' "$T/r.json" >> "$T/alerts.jsonl"
    [ "$n" -lt "$LIM" ] && break
    off=$((off + LIM))
  done
  rpc "$(jq -cn --arg u "/dvmdb/adom/$A/device" '{id:1,method:"get",session:null,params:[{url:$u,fields:["name","ip","platform_str","os_ver","sn"]}]}')" \
    | jq -c --arg a "$A" '.result[0].data[]? | {adom: $a, name, ip, platform: .platform_str, os: (.os_ver|tostring), sn}' >> "$T/devices.jsonl" 2>/dev/null
done

JQLIB='def esc: tostring | gsub("[\r\n\t]";" ") | gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
def nn: if . == "" or . == "N/A" or . == null then "(none)" else . end;'
M="$T/m"
{
jq -rs "$JQLIB"'(now - 86400) as $d1 | (now - 900) as $m15 | map(select(.t > $d1)) as $a |
  ($a | group_by([.adom, .sev, .devtype, .cat])[] | "faz_alerts_24h{adom=\"\(.[0].adom|esc)\",severity=\"\(.[0].sev|esc)\",devtype=\"\(.[0].devtype|nn|esc)\",category=\"\(.[0].cat|nn|esc)\"} \(length)"),
  ($a | group_by([.adom, .handler, .sev])[] | "faz_alerts_24h_by_handler{adom=\"\(.[0].adom|esc)\",handler=\"\(.[0].handler|nn|esc)\",severity=\"\(.[0].sev|esc)\"} \(length)"),
  ($a | group_by([.adom, .device, .devtype])[] | "faz_alerts_24h_by_device{adom=\"\(.[0].adom|esc)\",device=\"\(.[0].device|nn|esc)\",devtype=\"\(.[0].devtype|nn|esc)\"} \(length)"),
  ([$a[] | select(.ep != "" and .ep != "N/A")] | group_by([.ep, .user]) | map({ep: .[0].ep, user: .[0].user, n: length, hi: ([.[] | select(.sev == "critical" or .sev == "high")] | length)})
     | sort_by(-.n) | .[0:25][] | "faz_alerts_24h_by_endpoint{endpoint=\"\(.ep|esc)\",user=\"\(.user|nn|esc)\"} \(.n)",
                                 "faz_alerts_24h_by_endpoint_high{endpoint=\"\(.ep|esc)\",user=\"\(.user|nn|esc)\"} \(.hi)"),
  (["critical","high","medium","low"][] as $s | "faz_alerts_15m{severity=\"\($s)\"} \([.[] | select(.t > $m15 and .sev == $s)] | length)"),
  (group_by(.sev)[] | "faz_alerts_open_7d{severity=\"\(.[0].sev|esc)\"} \([.[] | select(.open)] | length)"),
  (group_by(.sev)[] | "faz_alerts_7d{severity=\"\(.[0].sev|esc)\"} \(length)"),
  ([$a[] | select(.sev == "critical" or .sev == "high")] | sort_by(-.t) | .[0:60][] |
     "faz_alert_recent{id=\"\(.id|esc)\",adom=\"\(.adom|esc)\",severity=\"\(.sev|esc)\",handler=\"\(.handler|nn|esc)\",subject=\"\(.subject | .[0:150] | esc)\",device=\"\(.device|nn|esc)\",endpoint=\"\(.ep|nn|esc)\",user=\"\(.user|nn|esc)\",open=\"\(if .open then "yes" else "no" end)\"} \(.t)")' "$T/alerts.jsonl"
jq -rs "$JQLIB"'.[] | "faz_device_info{adom=\"\(.adom|esc)\",device=\"\(.name|esc)\",ip=\"\(.ip // ""|esc)\",platform=\"\(.platform // ""|esc)\",os=\"\(.os|esc)\"} 1"' "$T/devices.jsonl"
} > "$M" 2>"$T/jqerr" || { warn "could not build metrics: $(head -c 200 "$T/jqerr")"; OK=0; }

[ "$OK" = 1 ] || : > "$M"
echo "faz_up $OK" >> "$M"
echo "faz_collector_last_run_timestamp $(date +%s)" >> "$M"
LC_ALL=C sort -u -o "$M" "$M"
awk '{k=$0; sub(/ [^ ]+$/, "", k); if (!seen[k]++) print}' "$M" > "$M.2" && mv "$M.2" "$M"
if [ "$MODE" = "--dry-run" ]; then cat "$M"; echo "== alerts read (7 days): $(wc -l < "$T/alerts.jsonl")" >&2; exit 0; fi
CODE=$(curl -s --max-time 20 -o "$T/resp" -w '%{http_code}' -X "$([ "$OK" = 1 ] && echo PUT || echo POST)" --data-binary @"$M" "$PG/metrics/job/fortianalyzer")
case "$CODE" in 2*) ;; *) warn "push to Pushgateway failed (HTTP $CODE): $(head -c 300 "$T/resp")";; esac

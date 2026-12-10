#!/usr/bin/env bash
# FortiClient endpoint data from FortiAnalyzer logs (ADOM FortiClient8, EMS HQ-EMS001) -> Pushgateway (job="forticlient").
# Uses FortiAnalyzer log search (needs the svc-grafana profile to have log-viewer read-write; nothing is changed).
# Endpoint list: FAZ Asset Identity Center (UEBA endpoints) - every endpoint FAZ knows, with last seen.
# Events: log search of the last 24 hours of fct-event, fct-netscan (security events) and fct-traffic logs
# (only endpoints whose EMS profile uploads logs to FAZ appear in the logs).
# FAZ times are local time (FAZ_TZ, default Europe/London - needs tzdata in the container).
# Credentials: faz.env (same file as faz-metrics.sh). Optional: FAZ_FCT_ADOMS="FortiClient8" (default).
#   ~/scripts/faz-fct-metrics.sh --dry-run
# Runs as CronJob monitoring/forticlient-collector every 30 minutes.
set -uo pipefail
umask 077
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/faz.env"
MODE=${1:-}
read -r -a COPTS <<<"${FAZ_CURL_OPTS:--k}"
ADOMS=${FAZ_FCT_ADOMS:-FortiClient8}
PG="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}'):9091}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
warn() { echo "$(date -u +%FT%T) WARNING: $*" >&2; }
rpc() { local c; c=$(curl -s "${COPTS[@]}" --max-time 120 -o "$T/rpc.out" -w '%{http_code}' -H @<(printf 'Authorization: Bearer %s\n' "$FAZ_API_KEY") \
          -H "Content-Type: application/json" -X POST "$FAZ_URL/jsonrpc" -d "$1" 2>"$T/rpc.err")
        [ "$c" = 200 ] || echo "{\"error\":{\"http\":\"$c\",\"curl\":\"$(head -c 120 "$T/rpc.err" | tr -d '"\n')\"}}" > "$T/rpc.out"
        cat "$T/rpc.out"; }
export TZ=${FAZ_TZ:-Europe/London}
S=$(date -d '24 hours ago' '+%Y-%m-%d %H:%M:%S'); E=$(date '+%Y-%m-%d %H:%M:%S')
Z=$(date +%z); OFF=$(( (${Z:0:1}1) * (10#${Z:1:2} * 3600 + 10#${Z:3:2} * 60) ))   # local -> UTC offset in seconds
NOW=$(date +%s)

# search <adom> <logtype> <outfile.jsonl> : start a log search task, wait for it, page through the results
search() {
  local A=$1 LT=$2 OUT=$3 R TID G P i off=0 total LIM=1000
  R=$(rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch" --arg lt "$LT" --arg s "$S" --arg e "$E" \
      '{jsonrpc:"2.0",id:1,method:"add",params:[{url:$u,apiver:3,logtype:$lt,device:[{devid:"All_FortiClient"}],"time-order":"desc","time-range":{start:$s,end:$e},filter:""}]}')")
  TID=$(jq -r '.result.tid // empty' <<<"$R")
  [ -n "$TID" ] || { warn "log search $LT in $A could not start: $(jq -c '.error // .result' <<<"$R" | head -c 200)"; return 1; }
  for i in $(seq 1 45); do
    G=$(rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch/$TID" '{jsonrpc:"2.0",id:2,method:"get",params:[{url:$u,apiver:3,offset:0,limit:1}]}')")
    P=$(jq -r '.result.percentage // 0' <<<"$G"); [ "$P" = 100 ] && break; sleep 2
  done
  [ "$P" = 100 ] || { warn "log search $LT in $A did not finish (at ${P}%)"; return 1; }
  total=$(jq -r '.result."total-count" // 0' <<<"$G")
  while [ "$off" -lt "$total" ] && [ "$off" -lt 30000 ]; do
    rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch/$TID" --argjson o "$off" --argjson l "$LIM" '{jsonrpc:"2.0",id:3,method:"get",params:[{url:$u,apiver:3,offset:$o,limit:$l}]}')" \
      | jq -c --arg lt "$LT" '.result.data[]? | {lt: $lt,
          t: ((.itime // .dtime // "") | tostring),
          host: (.hostname // ""), uid: (.uid // .fctuid // ""), user: (.user // ""), ip: (.deviceip // .srcip // ""),
          ver: (.fctver // ""), os: (.os // ""), type: (.type // ""), sub: (.subtype // ""), et: (.eventtype // ""),
          level: (.level // ""), msg: (.msg // "")}' >> "$OUT"
    off=$((off + LIM))
  done
  echo "$total" > "$OUT.total"
}

OK=1; : > "$T/logs.jsonl"; : > "$T/ep.jsonl"
# endpoint list from the Asset Identity Center (UEBA), paged
UTOTAL=0
for A in $ADOMS; do
  off=0; TOT=0
  while :; do
    R=$(rpc "$(jq -cn --arg u "/ueba/adom/$A/endpoints" --argjson o "$off" '{jsonrpc:"2.0",id:9,method:"get",params:[{url:$u,apiver:3,limit:500,offset:$o}]}')")
    [ "$(jq -r '.result.status.code // -1' <<<"$R")" = 0 ] || { warn "endpoint list from $A failed: $(jq -c '.result.status // .error' <<<"$R" | head -c 200)"; OK=0; break; }
    T1=$(jq -r '.result.status."total-endpoints" // 0' <<<"$R"); [ "$T1" -gt "${TOT:-0}" ] && TOT=$T1   # only some pages carry the total
    N=$(jq '.result.data | length' <<<"$R"); [ "$N" -gt 0 ] || break
    jq -c '.result.data[]' <<<"$R" >> "$T/ep.jsonl"
    off=$((off + N)); [ "$off" -lt "$TOT" ] && [ "$off" -lt 20000 ] || break
  done
  UTOTAL=$((UTOTAL + TOT))
done
ROWS=$(jq -r 'select(.detecttype != "by_sno") | .epid' "$T/ep.jsonl" | sort -u | wc -l)
[ "$ROWS" -gt "$UTOTAL" ] && UTOTAL=$ROWS   # never report fewer than we actually read
for A in $ADOMS; do
  for LT in fct-event fct-netscan fct-traffic; do search "$A" "$LT" "$T/logs.jsonl" || OK=0; done
done

JQLIB='def esc: tostring | gsub("[\r\n\t]";" ") | gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
def urld: gsub("%20";" ") | gsub("%2F";"/") | gsub("%3A";":") | gsub("%2C";",") | gsub("%27";"\u0027") | gsub("%22";"\"") | gsub("%28";"(") | gsub("%29";")")
          | gsub("%5C";"\\") | gsub("%3D";"=") | gsub("%26";"&") | gsub("%3F";"?") | gsub("%2D";"-") | gsub("%2E";".") | gsub("%25";"%");
def osshort: sub("^Microsoft ";"") | sub(" Edition.*$";"") | sub(", 64-bit.*$";"") | .[0:60];
def nn: if . == "" or . == null then "(none)" else . end;'
M="$T/m"
# merge: endpoint list + newest details from the logs, per hostname
jq -c --argjson off "$OFF" '
  def ts: if type == "number" then . elif (. // "") == "" then 0 else (tostring | .[0:19] | strptime("%Y-%m-%d %H:%M:%S") | mktime) - $off end;
  def s: (. // "") | tostring | if . == "(null)" or . == "N/A" then "" else . end;
  {src: "ueba", host: (.epname | s), t: (.lastseen | ts), user: ((.euname // .username // .lastuser // .user) | s),
   ip: ((.epip // .ipaddr // .ip) | s), ver: ((.fctver // .fct_version // .agentver) | s), os: ((.osname // .os // .ostype) | s), plat: (.detecttype | s)}' \
  "$T/ep.jsonl" > "$T/ep2.jsonl" 2>"$T/jqerr" || { warn "could not read endpoint list: $(head -c 300 "$T/jqerr")"; OK=0; }
jq -c --argjson off "$OFF" 'def ts: if . == "" then 0 else (.[0:19] | strptime("%Y-%m-%d %H:%M:%S") | mktime) - $off end; .t |= ts' \
  "$T/logs.jsonl" > "$T/logs2.jsonl" && mv "$T/logs2.jsonl" "$T/logs.jsonl"
if [ "$MODE" = "--dry-run" ]; then
  echo "== endpoint list: $(wc -l < "$T/ep.jsonl") of $UTOTAL; fields seen: $(jq -sc 'map(keys) | add | unique' "$T/ep.jsonl" 2>/dev/null | head -c 600)" >&2
  echo "== sample endpoint: $(sed -n 2p "$T/ep.jsonl" | head -c 600)" >&2
fi
jq -rs --slurpfile ep "$T/ep2.jsonl" --argjson now "$NOW" --argjson utotal "$UTOTAL" "$JQLIB"'
  (group_by(.lt)[] | "fct_logs_24h{logtype=\"\(.[0].lt)\"} \(length)"),
  "fct_known_endpoints \($utotal)",
  "fct_endpoints_logging_24h \([.[] | select(.host != "") | .host | ascii_upcase] | unique | length)",
  # one row per endpoint: endpoint list + logs, newest values first (hostname compared upper-case)
  ([.[] | select(.host != "") | .src = "log"] + [$ep[] | select(.host != "" and .plat != "by_sno")]
    | map(.k = (.host | ascii_upcase)) | group_by(.k) | map(sort_by(.t) | reverse) | map({host: .[0].host,
      t: .[0].t, logs: (any(.[]; .src == "log")),
      user: ([.[] | select(.user != "")][0].user // ""), ip: ([.[] | select(.ip != "")][0].ip // ""),
      ver: ([.[] | select(.ver != "")][0].ver // ""), os: ([.[] | select(.os != "")][0].os // "" | osshort)})) as $ep |
  "fct_endpoints_24h \([$ep[] | select(.t > $now - 86400)] | length)",
  ($ep[0:3000][] | "fct_endpoint_last_seen_timestamp{hostname=\"\(.host|esc)\",user=\"\(.user|nn|esc)\",ip=\"\(.ip|esc)\",fctver=\"\(.ver|nn|esc)\",os=\"\(.os|nn|esc)\",logs=\"\(if .logs then "yes" else "no" end)\"} \(.t)"),
  ([$ep[] | select(.t > $now - 30*86400)] | group_by(.ver)[] | "fct_endpoints_by_version{fctver=\"\(.[0].ver|nn|esc)\"} \(length)"),
  ([$ep[] | select(.t > $now - 30*86400)] | group_by(.os)[] | "fct_endpoints_by_os{os=\"\(.[0].os|nn|esc)\"} \(length)"),
  # security events (fct-netscan / type securityevent)
  ([.[] | select(.lt == "fct-netscan" or .type == "securityevent")] as $sec |
    ($sec | group_by([.sub, .et, .level])[] | "fct_security_events_24h{subtype=\"\(.[0].sub|nn|esc)\",eventtype=\"\(.[0].et|nn|esc)\",level=\"\(.[0].level|nn|esc)\"} \(length)"),
    ($sec | group_by(.host) | map({h: .[0].host, n: length}) | sort_by(-.n) | .[0:25][] | "fct_security_events_by_endpoint_24h{hostname=\"\(.h|nn|esc)\"} \(.n)"),
    ($sec | group_by([.host, .sub, .et, (.msg|urld)]) | map(sort_by(.t) | last + {count: length}) | sort_by(-.t) | .[0:60][] |
       "fct_security_event_recent{hostname=\"\(.host|nn|esc)\",user=\"\(.user|nn|esc)\",subtype=\"\(.sub|nn|esc)\",eventtype=\"\(.et|nn|esc)\",level=\"\(.level|nn|esc)\",msg=\"\(.msg | urld | .[0:160] | esc)\",count=\"\(.count)\"} \(.t)")),
  # system events: what is being reported most
  ([.[] | select(.lt == "fct-event")] as $ev |
    ($ev | group_by([.et, .level])[] | "fct_system_events_24h{eventtype=\"\(.[0].et|nn|esc)\",level=\"\(.[0].level|nn|esc)\"} \(length)"),
    ($ev | group_by(.msg|urld) | map({m: (.[0].msg|urld), n: length, e: ([.[].host] | unique | length)}) | sort_by(-.n) | .[0:25][] |
       "fct_system_event_top_msg{msg=\"\(.m | .[0:160] | esc)\"} \(.n)", "fct_system_event_top_msg_endpoints{msg=\"\(.m | .[0:160] | esc)\"} \(.e)"))
' "$T/logs.jsonl" > "$M" 2>"$T/jqerr" || { warn "could not build metrics: $(head -c 300 "$T/jqerr")"; OK=0; }

[ "$OK" = 1 ] || : > "$M"
echo "fct_up $OK" >> "$M"
echo "fct_collector_last_run_timestamp $(date +%s)" >> "$M"
LC_ALL=C sort -u -o "$M" "$M"
awk '{k=$0; sub(/ [^ ]+$/, "", k); if (!seen[k]++) print}' "$M" > "$M.2" && mv "$M.2" "$M"
if [ "$MODE" = "--dry-run" ]; then grep -v '^fct_endpoint_last_seen' "$M"; grep '^fct_endpoint_last_seen' "$M" | head -15
  echo "== endpoint rows: $(grep -c '^fct_endpoint_last_seen' "$M"); log lines read: $(wc -l < "$T/logs.jsonl")" >&2; exit 0; fi
CODE=$(curl -s --max-time 30 -o "$T/resp" -w '%{http_code}' -X "$([ "$OK" = 1 ] && echo PUT || echo POST)" --data-binary @"$M" "$PG/metrics/job/forticlient")
case "$CODE" in 2*) ;; *) warn "push to Pushgateway failed (HTTP $CODE): $(head -c 300 "$T/resp")";; esac

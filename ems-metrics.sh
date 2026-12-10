#!/usr/bin/env bash
# FortiClient EMS (HQ-EMS001, 8.0) endpoint protection status -> Pushgateway (job="ems").
# Read-only: logs in as CABI_UK\svc-grafana (EMS role Grafana-RO), reads /api/v1/endpoints/index, logs out.
# Credentials: ems.env (EMS_URL, EMS_USER, EMS_PASSWORD). EMS times are local time (EMS_TZ, default Europe/London).
#   ~/scripts/ems-metrics.sh --dry-run
# Runs as CronJob monitoring/ems-collector every 15 minutes.
set -uo pipefail
umask 077
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/ems.env"
MODE=${1:-}
read -r -a COPTS <<<"${EMS_CURL_OPTS:--k}"
PG="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}'):9091}"
T=$(mktemp -d); J="$T/jar"
warn() { echo "$(date -u +%FT%T) WARNING: $*" >&2; }
esc() { local s=${1//\\/\\\\}; printf '%s' "${s//\"/\\\"}"; }
api() {  # api <method> <path> -> body on stdout, returns 1 on non-200
  local c; c=$(curl -s "${COPTS[@]}" --max-time 90 -b "$J" -c "$J" -o "$T/out" -w '%{http_code}' -X "$1" \
       -H "Referer: $EMS_URL" -H "X-CSRFToken: $(awk '$6=="csrftoken"{print $7}' "$J" 2>/dev/null)" "$EMS_URL$2" 2>"$T/err")
  [ "$c" = 200 ] || { warn "$1 $2 -> HTTP $c $(head -c 150 "$T/out" "$T/err" 2>/dev/null | tr -d '\n')"; return 1; }
  cat "$T/out"; }
logout() { [ -s "$J" ] && curl -s "${COPTS[@]}" --max-time 15 -b "$J" -H "Referer: $EMS_URL" \
            -H "X-CSRFToken: $(awk '$6=="csrftoken"{print $7}' "$J")" -X POST "$EMS_URL/api/v1/auth/signout" -o /dev/null; rm -rf "$T"; }
trap logout EXIT
export TZ=${EMS_TZ:-Europe/London}
Z=$(date +%z); OFF=$(( (${Z:0:1}1) * (10#${Z:1:2} * 3600 + 10#${Z:3:2} * 60) )); NOW=$(date +%s)

OK=1; : > "$T/ep.jsonl"
C=$(curl -s "${COPTS[@]}" --max-time 30 -c "$J" -o "$T/login" -w '%{http_code}' -H 'Content-Type: application/json' \
     -H "Referer: $EMS_URL" -X POST "$EMS_URL/api/v1/auth/signin" \
     --data-binary @<(printf '{"name":"%s","password":"%s"}' "$(esc "$EMS_USER")" "$(esc "$EMS_PASSWORD")"))
if [ "$C" != 200 ]; then
  warn "EMS login failed (HTTP $C): $(jq -c '.result.message // empty' "$T/login" 2>/dev/null | head -c 150)"; OK=0
else
  off=0; PAGE=200
  while [ "$OK" = 1 ]; do
    R=$(api GET "/api/v1/endpoints/index?offset=$off&count=$PAGE") || { OK=0; break; }
    N=$(jq '(.data.endpoints // .data.items // .data // []) | if type=="array" then length else 0 end' <<<"$R")
    jq -c '(.data.endpoints // .data.items // .data // [])[]' <<<"$R" >> "$T/ep.jsonl"
    off=$((off + N)); [ "$N" -ge "$PAGE" ] && [ "$off" -lt 20000 ] || break
  done
  TOTAL=$(api GET /api/v1/endpoints/count | jq -r '.data // 0') || TOTAL=0
  # detections: EMS returns events per FortiClient user, so only ask for machines that have events
  : > "$T/det.jsonl"
  jq -r 'select(.is_managed == true and .last_seen_fct_user_id != null) | . as $e |
         ([(if (.av_events_count // 0) > 0 then "antivirus" else empty end), (if (.rs_events_count // 0) > 0 then "antiransomware" else empty end)][]
          | [., ($e.last_seen_fct_user_id|tostring), ($e.name // $e.host)] | @tsv)' "$T/ep.jsonl" | head -200 > "$T/det.todo"
  while IFS=$'\t' read -r TY U H; do
    LT=""; [ "$TY" = antivirus ] && LT="&list_type%5B%5D=aggregate"
    R=$(api GET "/api/v1/events/index?type=$TY&client_user_id=$U&offset=0$LT&filters=%7B%7D&sorters=%7B%7D") || { warn "events $TY for $H failed"; continue; }
    jq -c --arg ty "$TY" --arg h "$H" '(.data.events // .data.items // .data.data // .data // []) | if type=="array" then .[] else empty end | {ty: $ty, h: $h, r: .}' <<<"$R" >> "$T/det.jsonl"
  done < "$T/det.todo"
fi

M="$T/m"
jq -rs --argjson off "$OFF" --argjson now "$NOW" --argjson total "${TOTAL:-0}" '
  def esc: tostring | gsub("[\r\n\t]";" ") | gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
  def nn: if . == "" or . == null then "(none)" else . end;
  def ts: if (. // "") == "" then 0 else (tostring | .[0:19] | strptime("%Y-%m-%dT%H:%M:%S") | mktime) - $off end;
  def osshort: (. // "") | sub("^Microsoft ";"") | sub(" Edition.*$";"") | sub(", 64-bit.*$";"") | sub(" \\(build.*$";"") | .[0:50];
  # fct_users: list of the FortiClient users on the endpoint; prefer the last one EMS saw
  def uname: if type == "object" then ((.username // .user_name // .user // .name // .account // .email // .upn // "") as $u
               | (.domain // "") as $d | if $u != "" and $d != "" and ($u | test("[\\\\@]") | not) then "\($d)\\\($u)" else $u end)
             elif type == "string" then . else "" end;
  def user: .last_seen_fct_user_id as $id | (.fct_users // []) | if type == "array" then
              (([.[] | select(type == "object" and (.id // .user_id) == $id)][0] // .[-1] // "") | uname) else uname end;
  [ .[] | select(.is_managed == true) | {
      host: (.name // .host // ""), user: (user | tostring), ip: (.ip_addr // ""), os: (.os_version | osshort),
      ver: (.fct_version // ""), policy: (.endpoint_policy_name // ""), group: ((.groups // [])[0].group_name // ""),
      model: (.model // ""), t: ([(.last_seen | ts), $now] | min), online: (.is_ems_online == true),
      problems: ([
        (if .av_enabled == false then "AV off" else empty end),
        (if .rtp_enabled == false then "Real-time protection off" else empty end),
        (if .client_av_sig_version_up_to_date == false then "AV signatures out of date" else empty end),
        (if .client_version_up_to_date == false then "FortiClient out of date" else empty end),
        (if .client_policy_synced == false then "Policy out of sync" else empty end),
        (if (.is_quarantined // 0) != 0 then "Quarantined" else empty end),
        (if (.av_events_count // 0) > 0 then "Malware detections" else empty end),
        (if .is_installed == false then "FortiClient not installed" else empty end)]),
      av: (.av_events_count // 0), pua: (.pua_events_count // 0), vuln: (.vuln_events_count // 0)
    } | select(.host != "") ] as $e |
  ($e | map(. + {seen7: (.t > $now - 7*86400), off30: (.t < $now - 30*86400)})) as $e |
  "ems_endpoints_total \($total)",
  "ems_endpoints_managed \($e | length)",
  "ems_endpoints_online \([$e[] | select(.online)] | length)",
  "ems_endpoints_seen_24h \([$e[] | select(.t > $now - 86400)] | length)",
  "ems_endpoints_offline_7d \([$e[] | select(.seen7 | not)] | length)",
  "ems_endpoints_offline_30d \([$e[] | select(.off30)] | length)",
  # problems counted only for endpoints seen in the last 7 days (old laptops would otherwise swamp the numbers)
  ([$e[] | select(.seen7) | .problems[]] | group_by(.)[] | "ems_problem_endpoints{problem=\"\(.[0])\"} \(length)"),
  "ems_endpoints_with_problems \([$e[] | select(.seen7 and (.problems | length) > 0)] | length)",
  ($e[] | "ems_endpoint_last_seen_timestamp{hostname=\"\(.host|esc)\",user=\"\(.user|nn|esc)\",ip=\"\(.ip|esc)\",fctver=\"\(.ver|nn|esc)\",os=\"\(.os|nn|esc)\",policy=\"\(.policy|nn|esc)\",group=\"\(.group|nn|esc)\",online=\"\(if .online then "yes" else "no" end)\",problems=\"\(.problems | join(", ") | nn | esc)\"} \(.t)"),
  ($e[] | select(.av > 0) | "ems_endpoint_malware_events{hostname=\"\(.host|esc)\",user=\"\(.user|nn|esc)\"} \(.av)"),
  ($e[] | select(.pua > 0) | "ems_endpoint_pua_events{hostname=\"\(.host|esc)\",user=\"\(.user|nn|esc)\"} \(.pua)"),
  ([$e[] | select(.seen7)] | group_by(.ver)[] | "ems_endpoints_by_version{fctver=\"\(.[0].ver|nn|esc)\"} \(length)"),
  ([$e[] | select(.seen7)] | group_by(.os)[] | "ems_endpoints_by_os{os=\"\(.[0].os|nn|esc)\"} \(length)"),
  ([$e[] | select(.seen7)] | group_by(.policy)[] | "ems_endpoints_by_policy{policy=\"\(.[0].policy|nn|esc)\"} \(length)"),
  ([$e[] | select(.seen7)] | group_by(.group)[] | "ems_endpoints_by_group{group=\"\(.[0].group|nn|esc)\"} \(length)")
' "$T/ep.jsonl" > "$M" 2>"$T/jqerr" || { warn "could not build metrics: $(head -c 300 "$T/jqerr")"; OK=0; }
[ -s "$T/det.jsonl" ] && jq -rs --argjson off "$OFF" --argjson now "$NOW" '
  def esc: tostring | gsub("[\r\n\t]";" ") | gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
  def nn: if . == "" or . == null then "(none)" else . end;
  def pick($ks): . as $o | [$ks[] | $o[.] // empty | select(. != "" and . != null)][0] // "";
  def ts: if type == "number" then (if . > 100000000000 then ./1000 else . end | floor)
          elif (. // "") == "" then 0
          else (tostring | sub(" ";"T") | .[0:19] | strptime("%Y-%m-%dT%H:%M:%S") | mktime) - $off end;
  map(.r as $r | {h, ty,
      t: ($r | pick(["last_time","last_event_time","event_time","time","date","datetime","created","created_at","timestamp","utc_time","detected_at","first_time"]) | ts? // 0),
      threat: ($r | pick(["virus_name","virus","threat_name","threat","malware_name","name","signature","risk_name","detection"]) | tostring),
      file: ($r | pick(["file_path","filepath","file","path","file_name","filename","object"]) | tostring),
      action: ($r | pick(["action","action_taken","status","result","disposition"]) | tostring),
      user: ($r | pick(["username","user_name","user","client_user"]) | tostring),
      n: ($r | pick(["count","event_count","total","hits"]) | tonumber? // 1)})
  | map(select(.t > $now - 30*86400)) | sort_by(-.t) | .[0:400] |
  (.[] | "ems_detection_timestamp{hostname=\"\(.h|esc)\",user=\"\(.user|nn|esc)\",type=\"\(.ty)\",threat=\"\(.threat|nn|.[0:120]|esc)\",file=\"\(.file|nn|.[0:200]|esc)\",action=\"\(.action|nn|esc)\",count=\"\(.n)\"} \(.t)"),
  "ems_detections_30d \(length)", "ems_detection_endpoints_30d \([.[].h] | unique | length)"
' "$T/det.jsonl" >> "$M" 2>>"$T/jqerr" || warn "could not read detections: $(tail -c 300 "$T/jqerr")"
grep -q '^ems_detections_30d' "$M" || { echo "ems_detections_30d 0"; echo "ems_detection_endpoints_30d 0"; } >> "$M"
[ "$OK" = 1 ] && [ -s "$T/ep.jsonl" ] || { OK=0; : > "$M"; }
echo "ems_up $OK" >> "$M"
echo "ems_collector_last_run_timestamp $(date +%s)" >> "$M"
LC_ALL=C sort -u -o "$M" "$M"
awk '{k=$0; sub(/ [^ ]+$/, "", k); if (!seen[k]++) print}' "$M" > "$M.2" && mv "$M.2" "$M"
if [ "$MODE" = "--dry-run" ]; then grep -v -E '^ems_(endpoint_|detection_timestamp)' "$M"; grep '^ems_endpoint_last_seen' "$M" | head -8
  grep '^ems_detection' "$M" | head -15
  echo "== detection lookups: $(wc -l < "$T/det.todo" 2>/dev/null) machine/type pairs, $(wc -l < "$T/det.jsonl" 2>/dev/null) records" >&2
  echo "== detection record fields: $(jq -sc 'map(.r | keys) | add | unique' "$T/det.jsonl" 2>/dev/null | head -c 800)" >&2
  echo "== first detection record: $(head -1 "$T/det.jsonl" 2>/dev/null | head -c 900)" >&2
  echo "== endpoint records read: $(wc -l < "$T/ep.jsonl"); fct_users sample: $(jq -c 'select(.fct_users != null and .fct_users != []) | .fct_users' "$T/ep.jsonl" | head -1 | head -c 300)" >&2; exit 0; fi
CODE=$(curl -s --max-time 30 -o "$T/resp" -w '%{http_code}' -X "$([ "$OK" = 1 ] && echo PUT || echo POST)" --data-binary @"$M" "$PG/metrics/job/ems")
case "$CODE" in 2*) ;; *) warn "push to Pushgateway failed (HTTP $CODE): $(head -c 300 "$T/resp")";; esac

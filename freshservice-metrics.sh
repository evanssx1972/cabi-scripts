#!/usr/bin/env bash
# Reads helpdesk tickets from Freshservice (read only) and pushes ticket figures to the on-prem Pushgateway as
# job="freshservice", workspace="<id>", for the Grafana dashboard "Helpdesk tickets (Freshservice)". Nothing is changed in Freshservice.
# Usage:  freshservice-metrics.sh [--dry-run]
# Key:    ~/.config/cabi/freshservice.env  (chmod 600), or the Secret mounted at CABI_ENV_DIR in the CronJob:
#           FRESHSERVICE_DOMAIN=cabinternational.freshservice.com
#           FRESHSERVICE_API_KEY=<API key: Freshservice > profile picture > Profile settings > Your API key>
#           FRESHSERVICE_WORKSPACE_ID=4
#         Optional, when the key can't list agents or groups (403):  FRESHSERVICE_AGENT_NAMES="1700001=Ann Smith;1700002=Bob Jones"
#                                                                     FRESHSERVICE_GROUP_NAMES="17000379790=Systems"
# Test:   ~/scripts/freshservice-metrics.sh --dry-run | less
# API use per run: about 4 + open tickets/30 + tickets updated in the last 8 days/100 calls (usually under 20).
set -uo pipefail
umask 077
DRY=""; [ "${1:-}" = "--dry-run" ] && DRY=1
D="${CABI_ENV_DIR:-$HOME/.config/cabi}"
. "$D/freshservice.env"
DOM="${FRESHSERVICE_DOMAIN:?FRESHSERVICE_DOMAIN missing}"; DOM="${DOM#https://}"; DOM="${DOM%%/*}"
WS="${FRESHSERVICE_WORKSPACE_ID:-}"
API="${FRESHSERVICE_API_URL:-https://$DOM/api/v2}"   # override only for testing
PG="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}'):9091}"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
OUT="$TMP/out.prom"; : > "$OUT"
OK=1
warn() { echo "$(date -u +%FT%T) WARNING: $*" >&2; }

# GET with the API key; waits and retries when Freshservice says "too many requests". Prints the body; returns 1 on failure.
get() {
  local url="$1" code body i
  for i in 1 2 3 4; do
    echo >> "$TMP/calls"
    code=$(curl -s --max-time 40 -o "$TMP/body" -D "$TMP/hdr" -w '%{http_code}' -u "$FRESHSERVICE_API_KEY:X" -H 'Content-Type: application/json' "$url")
    if [ "$code" = 429 ]; then
      local wait; wait=$(awk 'tolower($1)=="retry-after:"{print $2+0}' "$TMP/hdr" | tr -d '\r'); [ -z "$wait" ] && wait=30; [ "$wait" -gt 60 ] && wait=60
      sleep "$wait"; continue
    fi
    if [ "$code" = 200 ]; then cat "$TMP/body"; return 0; fi
    echo "$code" > "$TMP/lastcode"; return 1
  done
  echo 429 > "$TMP/lastcode"; return 1
}
wsq() { [ -n "$WS" ] && printf '&workspace_id=%s' "$WS"; }

# ---- names: groups, agents, statuses (fall back to the optional maps in the env file, then to "<kind> <id>")
names_from_env() { tr ';' '\n' <<<"${1:-}" | awk -F= 'NF>=2 && $1 ~ /^[0-9]+$/ {k=$1; sub(/^[^=]*=/,""); printf "%s\t%s\n", k, $0}'; }
: > "$TMP/groups.tsv"; : > "$TMP/agents.tsv"
p=1; while [ $p -le 10 ]; do
  R=$(get "$API/groups?per_page=100&page=$p$(wsq)") || { warn "can't list groups ($(cat "$TMP/lastcode" 2>/dev/null)); using FRESHSERVICE_GROUP_NAMES"; break; }
  jq -r '.groups[]? | "\(.id)\t\(.name)"' <<<"$R" >> "$TMP/groups.tsv"
  [ "$(jq '.groups | length' <<<"$R")" -lt 100 ] && break; p=$((p + 1))
done
p=1; while [ $p -le 20 ]; do
  R=$(get "$API/agents?per_page=100&page=$p") || { warn "can't list agents ($(cat "$TMP/lastcode" 2>/dev/null)); using FRESHSERVICE_AGENT_NAMES, others show as 'Agent <id>'"; break; }
  jq -r '.agents[]? | "\(.id)\t\(((.first_name // "") + " " + (.last_name // "")) | gsub("^ +| +$";""))"' <<<"$R" >> "$TMP/agents.tsv"
  [ "$(jq '.agents | length' <<<"$R")" -lt 100 ] && break; p=$((p + 1))
done
names_from_env "${FRESHSERVICE_GROUP_NAMES:-}" >> "$TMP/groups.tsv"
names_from_env "${FRESHSERVICE_AGENT_NAMES:-}" >> "$TMP/agents.tsv"
# status names (custom statuses included) from the ticket form; defaults if that call isn't allowed
STATUS='{"2":"Open","3":"Pending","4":"Resolved","5":"Closed"}'
if R=$(get "$API/ticket_form_fields$( [ -n "$WS" ] && printf '?workspace_id=%s' "$WS")"); then
  S=$(jq -c '[.ticket_fields[]? | select(.name=="status") | .choices[]? | {key: (.id|tostring), value: .value}] | from_entries' <<<"$R" 2>/dev/null)
  [ -n "$S" ] && [ "$S" != "{}" ] && STATUS="$S"
fi
OPEN_IDS=$(jq -r 'to_entries[] | select(.value | test("^(resolved|closed)$"; "i") | not) | .key' <<<"$STATUS")
QUERY="\"$(sed 's/^/status:/' <<<"$OPEN_IDS" | paste -sd' ' | sed 's/ / OR /g')\""
tsv2json() { jq -Rn '[inputs | split("\t") | select(length>=2) | {key: .[0], value: .[1]}] | from_entries' "$1"; }
GRPMAP=$(tsv2json "$TMP/groups.tsv"); AGTMAP=$(tsv2json "$TMP/agents.tsv")

# ---- open tickets: filter API, 30 a page, at most 10 pages (300 tickets) per query.
# One query per open status; a status with more than 300 is split again by priority (up to 1,200 per status).
: > "$TMP/open.json"; TOTAL_OPEN=0
fetch_open() {   # $1 = query text; appends tickets; prints the query's total
  local enc p=1 tot=0 R
  enc=$(jq -rn --arg q "\"$1\"" '$q|@uri')
  while [ $p -le 10 ]; do
    R=$(get "$API/tickets/filter?query=$enc&page=$p$(wsq)") || { warn "open tickets query failed ($(cat "$TMP/lastcode" 2>/dev/null)): $1"; return 1; }
    jq -c '.tickets[]?' <<<"$R" >> "$TMP/open.json"
    tot=$(jq -r '.total // 0' <<<"$R")
    [ "$(jq '.tickets | length' <<<"$R")" -lt 30 ] && break; p=$((p + 1))
  done
  echo "$tot"
}
for s in $OPEN_IDS; do
  before=$(wc -l < "$TMP/open.json")
  t=$(fetch_open "status:$s") || { OK=0; break; }
  if [ "$t" -gt 300 ]; then   # too many for one query: replace with one query per priority
    head -n "$before" "$TMP/open.json" > "$TMP/open.tmp" && mv "$TMP/open.tmp" "$TMP/open.json"
    t=0
    for pr in 1 2 3 4; do n=$(fetch_open "status:$s AND priority:$pr") || { OK=0; break 2; }; t=$((t + n)); done
  fi
  TOTAL_OPEN=$((TOTAL_OPEN + t))
done
# a ticket can't be in two statuses, but drop any repeat (a ticket changing status mid-run)
jq -c -s 'unique_by(.id)[]' "$TMP/open.json" > "$TMP/open.tmp" && mv "$TMP/open.tmp" "$TMP/open.json"

# ---- tickets updated in the last 8 days (with stats) for created / resolved / response times
: > "$TMP/recent.json"
SINCE=$(date -u -d '8 days ago' +%Y-%m-%dT00:00:00Z); p=1
while [ $OK = 1 ] && [ $p -le 30 ]; do
  R=$(get "$API/tickets?updated_since=$SINCE&per_page=100&page=$p&include=stats$(wsq)") || { warn "recent tickets query failed ($(cat "$TMP/lastcode" 2>/dev/null))"; OK=0; break; }
  jq -c '.tickets[]?' <<<"$R" >> "$TMP/recent.json"
  [ "$(jq '.tickets | length' <<<"$R")" -lt 100 ] && break; p=$((p + 1))
done

NOW=$(date +%s)
TODAY=$(TZ=Europe/London date -d 'today 00:00' +%s)
WEEK=$((NOW - 7 * 86400))

if [ $OK = 1 ]; then
JQCOMMON='def esc: tostring | gsub("[\r\n\t]";" ") | gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
def ts: if . == null or . == "" then null else (sub("\\.[0-9]+";"") | sub("([+-]00:?00)$";"Z") | fromdateiso8601) end;
def grp: if .group_id == null then "No group" else ($groups[(.group_id|tostring)] // "Group \(.group_id)") end;
def agt: if .responder_id == null then "Unassigned" else ($agents[(.responder_id|tostring)] // "Agent \(.responder_id)") end;
def pri: {"1":"Low","2":"Medium","3":"High","4":"Urgent"}[(.priority|tostring)] // "Priority \(.priority)";
def sta: $status[(.status|tostring)] // "Status \(.status)";
def src: {"1":"Email","2":"Portal","3":"Phone","4":"Chat","5":"Feedback widget","6":"Yammer","7":"AWS CloudWatch","8":"PagerDuty","9":"Walk-up","10":"Slack","11":"Teams"}[(.source|tostring)] // "Source \(.source)";'
# per open ticket (labels for the dashboard tables) + age buckets
jq -rs --argjson groups "$GRPMAP" --argjson agents "$AGTMAP" --argjson status "$STATUS" --argjson now "$NOW" "$JQCOMMON"'
  (.[] | (.created_at|ts) as $c | (.due_by|ts) as $d
   | "id=\"\(.id)\"" as $id
   | "freshservice_open_ticket{\($id),subject=\"\((.subject // "")[0:90]|esc)\",group=\"\(grp|esc)\",agent=\"\(agt|esc)\",priority=\"\(pri)\",status=\"\(sta|esc)\",type=\"\((.type // "Incident")|esc)\",source=\"\(src)\",category=\"\((.category // "Uncategorised")|esc)\"} 1",
     "freshservice_open_ticket_created_timestamp{\($id)} \($c // 0)",
     (select($d != null) | "freshservice_open_ticket_due_timestamp{\($id)} \($d)"),
     "freshservice_open_ticket_overdue{\($id)} \(if (.is_escalated == true) or ($d != null and $d < $now) then 1 else 0 end)",
     "freshservice_open_ticket_first_response_overdue{\($id)} \(if .fr_escalated == true then 1 else 0 end)"),
  (group_by(grp)[] | (.[0]|grp) as $g | map((.created_at|ts) as $c | ($now - ($c // $now)) / 86400) as $ages
   | [["1 Under 1 day",0,1],["2 1-3 days",1,3],["3 3-7 days",3,7],["4 1-4 weeks",7,28],["5 Over 4 weeks",28,1e9]][] as [$b,$lo,$hi]
   | "freshservice_open_by_age{group=\"\($g|esc)\",bucket=\"\($b)\"} \([$ages[] | select(. >= $lo and . < $hi)] | length)")
' "$TMP/open.json" >> "$OUT" || { warn "could not parse open tickets"; OK=0; }
# created / resolved today and in 7 days, response and resolution times (tickets resolved in the last 7 days)
jq -rs --argjson groups "$GRPMAP" --argjson agents "$AGTMAP" --argjson status "$STATUS" --argjson today "$TODAY" --argjson week "$WEEK" "$JQCOMMON"'
  map(. + {c: (.created_at|ts), r: ((.stats.resolved_at // .stats.closed_at)|ts), f: (.stats.first_responded_at|ts), d: (.due_by|ts)}) as $all
  | ($all | group_by(grp)[] | (.[0]|grp) as $g | "group=\"\($g|esc)\"" as $l
     | "freshservice_tickets_created{\($l),period=\"today\"} \(map(select(.c != null and .c >= $today)) | length)",
       "freshservice_tickets_created{\($l),period=\"7d\"} \(map(select(.c != null and .c >= $week)) | length)",
       "freshservice_tickets_resolved{\($l),period=\"today\"} \(map(select(.r != null and .r >= $today)) | length)",
       "freshservice_tickets_resolved{\($l),period=\"7d\"} \(map(select(.r != null and .r >= $week)) | length)",
       (map(select(.r != null and .r >= $week)) as $res
        | "freshservice_resolved_within_due{\($l),period=\"7d\"} \($res | map(select(.d != null and .r <= .d)) | length)",
          "freshservice_resolution_seconds_sum{\($l),period=\"7d\"} \($res | map(select(.c != null) | .r - .c) | add // 0)",
          "freshservice_resolution_seconds_count{\($l),period=\"7d\"} \($res | map(select(.c != null)) | length)"),
       (map(select(.f != null and .f >= $week and .c != null)) as $fr
        | "freshservice_first_response_seconds_sum{\($l),period=\"7d\"} \($fr | map(.f - .c) | add // 0)",
          "freshservice_first_response_seconds_count{\($l),period=\"7d\"} \($fr | length)")),
    ($all | map(select(.r != null and .r >= $week)) | group_by([grp, agt])[] | "freshservice_tickets_resolved_by_agent{group=\"\(.[0]|grp|esc)\",agent=\"\(.[0]|agt|esc)\",period=\"7d\"} \(length)"),
    # per engineer and ticket type (Incident / Service Request): resolved in 7 days and time to resolve
    ($all | map(select(.r != null and .r >= $week)) | group_by([grp, agt, (.type // "Incident")])[]
     | "group=\"\(.[0]|grp|esc)\",agent=\"\(.[0]|agt|esc)\",type=\"\((.[0].type // "Incident")|esc)\",period=\"7d\"" as $l
     | "freshservice_agent_resolved{\($l)} \(length)",
       "freshservice_agent_resolution_seconds_sum{\($l)} \(map(select(.c != null) | .r - .c) | add // 0)",
       "freshservice_agent_resolution_seconds_count{\($l)} \(map(select(.c != null)) | length)"),
    # per engineer and type: tickets assigned to them that were created in the last 7 days (incoming workload)
    ($all | map(select(.c != null and .c >= $week)) | group_by([grp, agt, (.type // "Incident")])[]
     | "freshservice_agent_new_tickets{group=\"\(.[0]|grp|esc)\",agent=\"\(.[0]|agt|esc)\",type=\"\((.[0].type // "Incident")|esc)\",period=\"7d\"} \(length)")
' "$TMP/recent.json" >> "$OUT" || { warn "could not parse recent tickets"; OK=0; }
fi

N_OPEN=$(wc -l < "$TMP/open.json" | tr -d ' ')
if [ $OK = 1 ]; then
  echo "freshservice_open_tickets_total $TOTAL_OPEN" >> "$OUT"
  echo "freshservice_open_tickets_listed $N_OPEN" >> "$OUT"
else
  : > "$OUT"   # keep the last good figures in the Pushgateway; only report that this run failed
fi
echo "freshservice_up $OK" >> "$OUT"
CALLS=$(wc -l < "$TMP/calls" 2>/dev/null | tr -d ' '); echo "freshservice_api_calls ${CALLS:-0}" >> "$OUT"
echo "freshservice_collector_last_run_timestamp $NOW" >> "$OUT"
LC_ALL=C sort -o "$OUT" "$OUT"
[ $OK = 1 ] && [ "$TOTAL_OPEN" -gt "$N_OPEN" ] && warn "$TOTAL_OPEN open tickets but the filter API returns at most 300; the oldest are left out"

if [ -n "$DRY" ]; then cat "$OUT"; echo "# open tickets: $N_OPEN listed of $TOTAL_OPEN; API calls: $CALLS; open statuses: $QUERY" >&2; exit 0; fi
METHOD=$([ $OK = 1 ] && echo PUT || echo POST)
curl -sf --max-time 20 -X "$METHOD" --data-binary @"$OUT" "$PG/metrics/job/freshservice/workspace/${WS:-all}" >/dev/null \
  || warn "push to Pushgateway failed"

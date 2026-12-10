#!/usr/bin/env bash
# Reads monitor status, response times and uptime % from one UptimeRobot account (read-only API key) and
# pushes them to the on-prem Pushgateway as job="uptimerobot", account="<name>". Nothing is changed in UptimeRobot.
# Usage:  uptimerobot-metrics.sh [account] [--dry-run]      account defaults to "main"
# Keys:   main       -> ~/.config/cabi/uptimerobot.env            (UPTIMEROBOT_API_KEY=ur...)
#         operations -> ~/.config/cabi/uptimerobot-operations.env  (chmod 600; Read-Only API Key from
#                       UptimeRobot > Integrations & API > API)
# Test:   ~/scripts/uptimerobot-metrics.sh operations --dry-run
# Runs as CronJobs monitoring/uptimerobot-main and uptimerobot-operations. Old cron: */5 * * * * /home/its/scripts/uptimerobot-metrics.sh main >> /home/its/aks-health/uptimerobot-metrics.log 2>&1
#         2-59/5 * * * * /home/its/scripts/uptimerobot-metrics.sh operations >> /home/its/aks-health/uptimerobot-metrics.log 2>&1
set -uo pipefail
umask 077
ACCOUNT=main; DRY=""
for a in "$@"; do case "$a" in --dry-run) DRY=$a ;; *) ACCOUNT=$a ;; esac; done
[[ "$ACCOUNT" =~ ^[a-z0-9_-]+$ ]] || { echo "bad account name: $ACCOUNT" >&2; exit 1; }
D="${CABI_ENV_DIR:-$HOME/.config/cabi}"   # CronJob: Secret mounted at CABI_ENV_DIR
if [ "$ACCOUNT" = main ]; then ENV="$D/uptimerobot.env"; else ENV="$D/uptimerobot-$ACCOUNT.env"; fi
. "$ENV"
API="https://api.uptimerobot.com/v2/getMonitors"
PG="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}'):9091}"
OUT=$(mktemp); trap 'rm -f "$OUT"' EXIT

# status: 0 paused, 1 not checked yet, 2 up, 8 seems down, 9 down
JQ='def esc: tostring | gsub("[\r\n\t]";" ") | gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
def typ: {"1":"http","2":"keyword","3":"ping","4":"port","5":"heartbeat"}[tostring] // "other";
.monitors[]
| (if .type == 5 then "" else (.url // "") end) as $u
| "id=\"\(.id)\",name=\"\(.friendly_name|esc)\",url=\"\($u|esc)\",type=\"\(.type|typ)\"" as $l
| "uptimerobot_monitor_status{\($l)} \(.status)",
  "uptimerobot_monitor_paused{\($l)} \(if .status == 0 then 1 else 0 end)",
  (select(.status == 2 or .status == 8 or .status == 9)
     | "uptimerobot_monitor_up{\($l)} \(if .status == 2 then 1 else 0 end)"),
  (((.custom_uptime_ratio // "") | tostring | split("-")) as $r
     | [["1d",0],["7d",1],["30d",2]][] as [$p,$i]
     | select(($r[$i] // "") != "")
     | "uptimerobot_monitor_uptime_ratio{\($l),period=\"\($p)\"} \($r[$i] | tonumber)"),
  (select((.response_times // []) | length > 0)
     | "uptimerobot_monitor_response_ms{\($l)} \(.response_times[0].value)"),
  (select((.average_response_time // "") != "")
     | "uptimerobot_monitor_avg_response_ms{\($l)} \(.average_response_time | tonumber)"),
  (select((.ssl.expires? // 0) > 0)
     | "uptimerobot_monitor_ssl_expiry_timestamp{\($l)} \(.ssl.expires)")'

OK=1; OFFSET=0; TOTAL=0
while :; do
  R=$(curl -s --max-time 40 -X POST "$API" -H "Content-Type: application/x-www-form-urlencoded" \
        --data-urlencode api_key@<(printf '%s' "$UPTIMEROBOT_API_KEY") -d "format=json&offset=$OFFSET&limit=50" \
        -d "custom_uptime_ratios=1-7-30&response_times=1&response_times_limit=1&ssl=1")
  if [ "$(jq -r '.stat // empty' <<<"$R" 2>/dev/null)" != "ok" ]; then
    echo "$(date -u +%FT%T) WARNING: UptimeRobot API call failed ($ACCOUNT): $(jq -r '.error.message? // .error.type? // .' <<<"$R" 2>/dev/null | head -c 200)" >&2
    OK=0; break
  fi
  jq -r "$JQ" <<<"$R" >> "$OUT" || { echo "$(date -u +%FT%T) WARNING: could not parse UptimeRobot response ($ACCOUNT)" >&2; OK=0; break; }
  TOTAL=$(jq -r '.pagination.total // 0' <<<"$R")
  OFFSET=$((OFFSET + 50))
  [ "$OFFSET" -ge "$TOTAL" ] && break
  sleep 7   # free plan allows 10 API calls a minute
done

if [ "$OK" = 1 ]; then
  echo "uptimerobot_monitors_total $TOTAL" >> "$OUT"
else
  # keep the last good monitor data in the Pushgateway; only report that this run failed
  : > "$OUT"
fi
echo "uptimerobot_up $OK" >> "$OUT"
echo "uptimerobot_collector_last_run_timestamp $(date +%s)" >> "$OUT"
LC_ALL=C sort -o "$OUT" "$OUT"   # keep each metric's lines together

if [ "$DRY" = "--dry-run" ]; then cat "$OUT"; exit 0; fi
# PUT replaces the whole group (so deleted monitors disappear); POST on failure only updates the two health lines
METHOD=$([ "$OK" = 1 ] && echo PUT || echo POST)
curl -sf --max-time 20 -X "$METHOD" --data-binary @"$OUT" "$PG/metrics/job/uptimerobot/account/$ACCOUNT" >/dev/null \
  || echo "$(date -u +%FT%T) WARNING: push to Pushgateway failed ($ACCOUNT)" >&2

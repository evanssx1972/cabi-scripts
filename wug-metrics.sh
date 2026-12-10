#!/usr/bin/env bash
# Reads device and active-monitor status from WhatsUp Gold (hq-wug1, REST API on 9644, read-only user "Grafana")
# and pushes it to the on-prem Pushgateway as job="whatsupgold". Nothing is changed in WhatsUp Gold.
# Setup:  nano ~/.config/cabi/wug.env  &&  chmod 600 ~/.config/cabi/wug.env
#           WUG_URL=https://hq-wug1.cabi.org:9644
#           WUG_USER=Grafana
#           WUG_PASSWORD='...'
#           WUG_CURL_OPTS=-k        # WUG uses its own certificate; set to "--cacert /path/ca.pem" to verify it
# Test:   ~/scripts/wug-metrics.sh --dry-run
# Runs as CronJob monitoring/wug-collector (see collectors-cronjobs.yaml). Old cron: */2 * * * * /home/its/scripts/wug-metrics.sh >> /home/its/aks-health/wug-metrics.log 2>&1
set -uo pipefail
umask 077
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/wug.env"   # CronJob: Secret mounted at CABI_ENV_DIR
DRY=${1:-}
read -r -a COPTS <<<"${WUG_CURL_OPTS:--k}"
PG="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}'):9091}"
OUT=$(mktemp); trap 'rm -f "$OUT"' EXIT
warn() { echo "$(date -u +%FT%T) WARNING: $*" >&2; }

# wug_device_status: 0 up, 1 up but some monitors down, 2 down, 3 maintenance, 4 unknown
JQ='def esc: tostring | gsub("[\r\n\t]";" ") | gsub("^\\s+|\\s+$";"") | gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
def code: if .worstState == "Up" then 0
          elif .bestState == "Down" then 2
          elif .worstState == "Down" then 1
          elif .worstState == "Maintenance" or .bestState == "Maintenance" then 3
          else 4 end;
def mon: if type == "object" then (.monitorTypeName // .name // .description // .argument // tojson) else . end | esc;
.data.devices[]
| "id=\"\(.id)\",name=\"\(.name|esc)\",host=\"\(.hostName // ""|esc)\",address=\"\(.networkAddress // ""|esc)\",role=\"\(.role // "Not set"|esc)\",os=\"\(.os // "Not set"|esc)\"" as $l
| "wug_device_status{\($l)} \(code)",
  "wug_device_monitors_total{\($l)} \(.totalActiveMonitors // 0)",
  "wug_device_monitors_down{\($l)} \(.totalActiveMonitorsDown // 0)",
  ((.downActiveMonitors // [])[] | "wug_device_down_monitor{\($l),monitor=\"\(mon)\"} 1")'

OK=1; TOTAL=0
TOKEN=$(curl -s "${COPTS[@]}" --max-time 20 -X POST "$WUG_URL/api/v1/token" --data-urlencode grant_type=password \
          --data-urlencode "username=$WUG_USER" --data-urlencode password@<(printf '%s' "$WUG_PASSWORD") | jq -r '.access_token // empty' 2>/dev/null)
if [ -z "$TOKEN" ]; then
  warn "could not log in to WhatsUp Gold at $WUG_URL as $WUG_USER"; OK=0
else
  PAGE=0
  while :; do
    R=$(curl -s "${COPTS[@]}" --max-time 50 -H "Authorization: Bearer $TOKEN" \
          "$WUG_URL/api/v1/device-groups/0/devices?limit=500&pageId=$PAGE")
    if ! jq -e '.data.devices' >/dev/null 2>&1 <<<"$R"; then
      warn "device list call failed: $(head -c 200 <<<"$R")"; OK=0; break
    fi
    jq -r "$JQ" <<<"$R" >> "$OUT" || { warn "could not parse device list"; OK=0; break; }
    N=$(jq '.data.devices | length' <<<"$R"); TOTAL=$((TOTAL + N))
    NEXT=$(jq -r '.paging.nextPageId // empty' <<<"$R")
    if [ "$N" = 0 ] || [ -z "$NEXT" ] || [ "$NEXT" = "$PAGE" ] || [ "$TOTAL" -gt 20000 ]; then break; fi
    PAGE=$NEXT
  done
fi

if [ "$OK" = 1 ]; then
  # a device can appear in more than one page/group listing - keep one line per series
  sort -u -o "$OUT" "$OUT"
  echo "wug_devices_total $(grep -c '^wug_device_status' "$OUT")" >> "$OUT"
else
  : > "$OUT"   # keep the last good device data in the Pushgateway; only report that this run failed
fi
echo "wug_up $OK" >> "$OUT"
echo "wug_collector_last_run_timestamp $(date +%s)" >> "$OUT"
LC_ALL=C sort -o "$OUT" "$OUT"   # keep each metric's lines together

if [ "$DRY" = "--dry-run" ]; then cat "$OUT"; exit 0; fi
METHOD=$([ "$OK" = 1 ] && echo PUT || echo POST)
curl -sf --max-time 20 -X "$METHOD" --data-binary @"$OUT" "$PG/metrics/job/whatsupgold" >/dev/null \
  || warn "push to Pushgateway failed"

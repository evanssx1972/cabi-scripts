#!/usr/bin/env bash
# Dell PowerVault ME5 (ME5024/ME5224...) -> Pushgateway, job="me5". Read-only (a Monitor-role user is enough).
# Pools, snapshot space, volumes and their snapshots, and component health, so a pool or volume filling up
# (e.g. with snapshots) is seen - and alerted on - before it happens.
#   ME5_URL=https://<array mgmt IP>  ME5_USER=...  ME5_PASS=...   (me5.env in Secret cabi-collector-creds)
#   ME5_NAME=hq-me5 (label "array", optional)   PUSHGATEWAY_URL (default in-cluster)
#   ./me5-metrics.sh --debug   prints the raw field names of each API call (to check field names on a new firmware)
set -uo pipefail
ENVF=${ENVF:-/creds/me5.env}; [ -f "$ENVF" ] && . "$ENVF"
: "${ME5_URL:?ME5_URL not set}" "${ME5_USER:?}" "${ME5_PASS:?}"
ARRAY=${ME5_NAME:-me5}; PG=${PUSHGATEWAY_URL:-http://pushgateway.monitoring.svc:9091}
DEBUG=${1:-}; TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
log() { echo "$(date -u +%FT%T) $*" >&2; }
C=(curl -sk --max-time 60 -H 'datatype: json')

# ---- login: ME5 accepts Basic auth on /api/login; older firmware wants /api/login/<sha256(user_pass)>
KEY=$("${C[@]}" -u "$ME5_USER:$ME5_PASS" "$ME5_URL/api/login" | jq -r '.status[0].response // empty' 2>/dev/null)
if [ -z "$KEY" ] || [ ${#KEY} -lt 16 ]; then
  H=$(printf '%s_%s' "$ME5_USER" "$ME5_PASS" | sha256sum | cut -d' ' -f1)
  KEY=$("${C[@]}" "$ME5_URL/api/login/$H" | jq -r '.status[0].response // empty' 2>/dev/null)
fi
UP=1
if [ -z "$KEY" ] || [ ${#KEY} -lt 16 ]; then log "ERROR: login to $ME5_URL failed"; UP=0; fi
get() { "${C[@]}" -H "sessionKey: $KEY" "$ME5_URL/api/show/$1" > "$TMP/$2.json" 2>/dev/null
        [ "$DEBUG" = "--debug" ] && { echo "== $1"; jq -r 'to_entries[] | select(.key!="status") | "\(.key): \(.value[0] // {} | keys | join(" "))"' "$TMP/$2.json" 2>/dev/null; }
        jq -e . "$TMP/$2.json" >/dev/null 2>&1 || echo '{}' > "$TMP/$2.json"; }
OUT="$TMP/out.prom"; : > "$OUT"
m() { echo "$1 $2" >> "$OUT"; }
if [ "$UP" = 1 ]; then
  get pools pools; get volumes volumes; get snapshots snapshots; get snapshot-space snapspace
  get system system; get controllers controllers; get disk-groups dgs
  get controller-statistics cstats; get volume-statistics vstats; get host-port-statistics pstats
  [ "$DEBUG" = "--debug" ] && exit 0
  A="array=\"$ARRAY\""
  # Sizes: the API's *-numeric size fields are in 512-byte blocks. Health-numeric: 0 OK, 1 degraded, 2 fault, 3 unknown, 4 n/a.
  jq -r --arg a "$A" '
    def b(f): ((f // 0) | tonumber) * 512;
    (.pools // [])[] | "{\($a),pool=\"\(.name)\"}" as $l |
      "me5_pool_size_bytes\($l) \(b(."total-size-numeric"))",
      "me5_pool_available_bytes\($l) \(b(."total-avail-numeric"))",
      "me5_pool_snapshot_bytes\($l) \(b(."snap-size-numeric"))",
      "me5_pool_health\($l) \(."health-numeric" // 3)"' "$TMP/pools.json" >> "$OUT"
  jq -r --arg a "$A" '
    def b(f): ((f // 0) | tonumber) * 512;
    (.["snapshot-space"] // .["snap-space"] // [])[] | "{\($a),pool=\"\(.pool // ."pool-name" // "?")\"}" as $l |
      "me5_snapshot_space_limit_bytes\($l) \(b(."limit-size-numeric" // ."limit-numeric"))",
      "me5_snapshot_space_used_bytes\($l) \(b(."allocated-size-numeric" // ."allocated-numeric" // ."used-size-numeric"))"' "$TMP/snapspace.json" >> "$OUT"
  jq -r --arg a "$A" '
    def b(f): ((f // 0) | tonumber) * 512;
    (.volumes // [])[] | "{\($a),volume=\"\(."volume-name" // .name)\",pool=\"\(."storage-pool-name" // .pool // "?")\"}" as $l |
      "me5_volume_size_bytes\($l) \(b(."size-numeric"))",
      "me5_volume_allocated_bytes\($l) \(b(."allocated-size-numeric"))",
      "me5_volume_health\($l) \(."health-numeric" // 3)"' "$TMP/volumes.json" >> "$OUT"
  # snapshots: count, space and oldest per base volume
  jq -r --arg a "$A" '
    def b(f): ((f // 0) | tonumber) * 512;
    [(.snapshots // [])[] | {v: (."base-volume" // ."master-volume-name" // "?"),
        sz: b(."total-size-numeric" // ."snap-data-numeric" // ."snapshot-size-numeric"),
        t: ((."creation-date-time-numeric" // 0) | tonumber)}]
    | group_by(.v)[] | "{\($a),volume=\"\(.[0].v)\"}" as $l |
      "me5_volume_snapshots\($l) \(length)",
      "me5_volume_snapshot_bytes\($l) \(map(.sz) | add)",
      "me5_volume_oldest_snapshot_timestamp\($l) \(map(.t) | map(select(. > 0)) | min // 0)"' "$TMP/snapshots.json" >> "$OUT"
  m "me5_snapshots_total{$A}" "$(jq '(.snapshots // []) | length' "$TMP/snapshots.json")"
  jq -r --arg a "$A" '(.system // [])[] | "me5_system_health{\($a),system=\"\(."system-name" // "?")\"} \(."health-numeric" // 3)"' "$TMP/system.json" >> "$OUT"
  jq -r --arg a "$A" '(.controllers // [])[] | "me5_controller_health{\($a),controller=\"\(."controller-id" // ."durable-id" // "?")\"} \(."health-numeric" // 3)"' "$TMP/controllers.json" >> "$OUT"
  jq -r --arg a "$A" '(.["disk-groups"] // [])[] | "me5_disk_group_health{\($a),disk_group=\"\(.name)\"} \(."health-numeric" // 3)"' "$TMP/dgs.json" >> "$OUT"
  # ---- performance. iops / bytes-per-second are the array's own current rates; data-read/written are running totals
  # (bytes) - use rate() on *_total. Response times are microseconds on the array -> seconds here.
  jq -r --arg a "$A" '
    def n(f): (f // 0) | tostring | gsub("[^0-9.]"; "") | if . == "" then 0 else tonumber end;
    (.["controller-statistics"] // [])[] | "{\($a),controller=\"\(."durable-id" // "?" | sub("^controller_"; ""))\"}" as $l |
      "me5_controller_cpu_percent\($l) \(n(."cpu-load"))",
      "me5_controller_iops\($l) \(n(.iops))",
      "me5_controller_bytes_per_second\($l) \(n(."bytes-per-second-numeric"))",
      "me5_controller_write_cache_used_percent\($l) \(n(."write-cache-used"))",
      "me5_controller_read_bytes_total\($l) \(n(."data-read-numeric"))",
      "me5_controller_written_bytes_total\($l) \(n(."data-written-numeric"))"' "$TMP/cstats.json" >> "$OUT"
  jq -r --arg a "$A" '
    def n(f): (f // 0) | tostring | gsub("[^0-9.]"; "") | if . == "" then 0 else tonumber end;
    (.["volume-statistics"] // [])[] | "{\($a),volume=\"\(."volume-name" // "?")\"}" as $l |
      "me5_volume_iops\($l) \(n(.iops))",
      "me5_volume_bytes_per_second\($l) \(n(."bytes-per-second-numeric"))",
      "me5_volume_read_bytes_total\($l) \(n(."data-read-numeric"))",
      "me5_volume_written_bytes_total\($l) \(n(."data-written-numeric"))"' "$TMP/vstats.json" >> "$OUT"
  jq -r --arg a "$A" '
    def n(f): (f // 0) | tostring | gsub("[^0-9.]"; "") | if . == "" then 0 else tonumber end;
    (.["host-port-statistics"] // [])[] | "{\($a),port=\"\(."durable-id" // "?" | sub("^hostport_"; ""))\"}" as $l |
      "me5_port_iops\($l) \(n(.iops))",
      "me5_port_bytes_per_second\($l) \(n(."bytes-per-second-numeric"))",
      "me5_port_response_seconds\($l) \(n(."avg-rsp-time") / 1000000)",
      "me5_port_read_response_seconds\($l) \(n(."avg-read-rsp-time") / 1000000)",
      "me5_port_write_response_seconds\($l) \(n(."avg-write-rsp-time") / 1000000)",
      "me5_port_queue_depth\($l) \(n(."queue-depth"))"' "$TMP/pstats.json" >> "$OUT"
  [ -s "$OUT" ] || { log "WARNING: logged in but no data parsed - run with --debug and check field names"; UP=0; }
fi
m "me5_up{array=\"$ARRAY\"}" "$UP"
m "me5_collector_last_run_timestamp{array=\"$ARRAY\"}" "$(date +%s)"
if curl -sf --max-time 20 -X PUT --data-binary @"$OUT" "$PG/metrics/job/me5/array/$ARRAY" >/dev/null; then
  log "pushed $(grep -c . "$OUT") ME5 metrics ($(grep -c '^me5_pool_size' "$OUT") pools, $(grep -c '^me5_volume_size' "$OUT") volumes, $(grep -c '^me5_volume_snapshots{' "$OUT") volumes with snapshots)"
else log "WARNING: push to $PG failed"; exit 1; fi

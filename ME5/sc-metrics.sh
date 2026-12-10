#!/usr/bin/env bash
# Dell SC-series (Compellent SCv3020) -> Pushgateway, job="compellent". Read-only (a Reporter user is enough).
# Through the Dell Storage Manager Data Collector REST API (HQ-APP001:3033). Capacity, disk folders, controllers,
# volumes and their snapshots (replays), and the most recent IO usage (IOPS, throughput, latency).
#   SC_URL=https://HQ-APP001.cabi.org:3033  SC_USER=svc-grafana  SC_PASS=...   (sc.env in Secret sc-collector-creds)
#   ./sc-metrics.sh --debug    print the raw fields of each call (incl. error text) instead of pushing
set -uo pipefail
ENVF=${ENVF:-/creds/sc.env}; [ -f "$ENVF" ] && . "$ENVF"
: "${SC_URL:?SC_URL not set}" "${SC_USER:?}" "${SC_PASS:?}"
PG=${PUSHGATEWAY_URL:-http://pushgateway.monitoring.svc:9091}; DEBUG=${1:-}
T=$(mktemp -d); trap 'curl -sk --max-time 10 -b "$T/ck" -H "x-dell-api-version: 4.1" -X POST -d "{}" "$SC_URL/api/rest/ApiConnection/Logout" >/dev/null 2>&1; rm -rf "$T"' EXIT
log() { echo "$(date -u +%FT%T) $*" >&2; }
H=(-sk --max-time 90 -b "$T/ck" -H 'x-dell-api-version: 4.1' -H 'Content-Type: application/json')
get()  { curl "${H[@]}" "$SC_URL/api/rest/$1" -o "$T/r.json" -w '%{http_code}' 2>/dev/null; }
post() { curl "${H[@]}" -X POST -d "${2:-{\}}" "$SC_URL/api/rest/$1" -o "$T/r.json" -w '%{http_code}' 2>/dev/null; }
dbg()  { [ "$DEBUG" = "--debug" ] && { echo "== $1 (HTTP $2)"; jq -c 'if type=="array" then .[0] else . end' "$T/r.json" 2>/dev/null | cut -c1-900 || head -c 400 "$T/r.json"; }; true; }
# "1234 Bytes" -> 1234 ; numbers pass through
NUM='def num: if type=="number" then . elif type=="string" then (capture("(?<n>-?[0-9.]+)").n // "0" | tonumber) else 0 end;'
# date strings (ISO or "11/19/2026 01:00:01 AM") -> epoch seconds, 0 if unknown
TS='def ts: if type!="string" or .=="" then 0 else (try (sub("\\.[0-9]+";"") | sub("Z$";"") | strptime("%Y-%m-%dT%H:%M:%S") | mktime) catch (try (capture("(?<mo>[0-9]+)/(?<d>[0-9]+)/(?<y>[0-9]{4}) (?<h>[0-9]+):(?<mi>[0-9]+):(?<s>[0-9]+) ?(?<ap>[AaPp][Mm])?") | ((.h|tonumber) % 12 + (if (.ap // "" | ascii_upcase) == "PM" then 12 else 0 end)) as $h | "\(.y)-\(.mo|tonumber|tostring|if length==1 then "0"+. else . end)-\(.d|tonumber|tostring|if length==1 then "0"+. else . end)T\($h|tostring|if length==1 then "0"+. else . end):\(.mi):\(.s)" | strptime("%Y-%m-%dT%H:%M:%S") | mktime) catch 0)) end;'
OUT="$T/out.prom"; : > "$OUT"; UP=1
# performance: GetHistoricalIoUsage over the last 15 minutes, newest sample used (Dell Storage Manager samples every ~5 min)
HF="{\"HistoricalFilter\":{\"FilterTime\":\"Other\",\"StartTime\":\"$(date -u -d '-15 min' +%Y-%m-%dT%H:%M:%SZ)\",\"EndTime\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"UseCurrent\":false}}"

code=$(curl -sk --max-time 30 -c "$T/ck" -u "$SC_USER:$SC_PASS" -X POST -H 'x-dell-api-version: 4.1' -H 'Content-Type: application/json' -d '{}' \
       "$SC_URL/api/rest/ApiConnection/Login" -o "$T/r.json" -w '%{http_code}')
[ "$code" = 200 ] || { log "ERROR: login failed (HTTP $code)"; UP=0; }
if [ "$UP" = 1 ]; then
  get StorageCenter/StorageCenter >/dev/null; cp "$T/r.json" "$T/scs.json"
  for sc in $(jq -r '.[] | select(.connected == true) | .instanceId' "$T/scs.json"); do
    name=$(jq -r --arg i "$sc" '.[] | select(.instanceId == $i) | .name' "$T/scs.json"); L="array=\"$name\""
    jq -r --arg l "$L" --arg i "$sc" '.[] | select(.instanceId == $i) | "sc_status{\($l),version=\"\(.version)\",model=\"\(.modelSeries // "")\"} \(if .status=="Up" then 1 else 0 end)"' "$T/scs.json" >> "$OUT"
    # whole-array capacity
    c=$(get "StorageCenter/StorageCenter/$sc/StorageUsage"); dbg StorageUsage "$c"
    jq -r --arg l "$L" "$NUM"' . as $u | ["configured","used","free","available","allocated","spare","alertThreshold"][] as $k |
        "sc_space_bytes{\($l),type=\"\($k | ascii_downcase)\"} \($u[$k + "Space"] | num)"' "$T/r.json" >> "$OUT"
    jq -r --arg l "$L" "$NUM"' "sc_storage_alert_threshold_percent{\($l)} \(.storageAlertThreshold | num)"' "$T/r.json" >> "$OUT"
    # controllers
    c=$(get "StorageCenter/StorageCenter/$sc/ControllerList"); dbg ControllerList "$c"
    jq -r --arg l "$L" '.[] | "sc_controller_up{\($l),controller=\"\(.name)\"} \(if .status=="Up" then 1 else 0 end)"' "$T/r.json" >> "$OUT"
    # disk folders (the SC's pools of disks)
    c=$(get "StorageCenter/StorageCenter/$sc/DiskFolderList"); dbg DiskFolderList "$c"; cp "$T/r.json" "$T/df.json"
    jq -r --arg l "$L" "$NUM$TS"' .[] | "{\($l),folder=\"\(.name)\"}" as $f |
        "sc_disk_folder_up\($f) \(if .status=="Up" then 1 else 0 end)",
        "sc_disk_folder_disks\($f) \(.diskCount | num)",
        "sc_disk_folder_unhealthy_disks\($f) \(.unhealthyCount | num)",
        "sc_disk_folder_spare_disks\($f) \(.spareCount | num)",
        "sc_disk_folder_estimated_full_timestamp\($f) \(.estimatedFullDate | ts)"' "$T/df.json" >> "$OUT"
    for df in $(jq -r '.[].instanceId' "$T/df.json"); do
      dn=$(jq -r --arg i "$df" '.[] | select(.instanceId == $i) | .name' "$T/df.json")
      c=$(get "StorageCenter/ScDiskFolder/$df/StorageUsage"); dbg "DiskFolder $dn StorageUsage" "$c"
      [ "$c" = 200 ] && jq -r --arg f "$L,folder=\"$dn\"" "$NUM"' . as $u | ["used","free","allocated","spare"][] as $k |
          select($u[$k + "Space"] != null) | "sc_disk_folder_space_bytes{\($f),type=\"\($k)\"} \($u[$k + "Space"] | num)"' "$T/r.json" >> "$OUT"
    done
    # array performance (newest sample) - front-end = what the hosts see
    c=$(post "StorageCenter/StorageCenter/$sc/GetHistoricalIoUsage" "$HF"); dbg "array GetHistoricalIoUsage" "$c"
    [ "$c" = 200 ] && jq -r --arg l "$L" "$NUM"' (if type=="array" then (sort_by(.time) | .[-1]) else . end) as $p | select($p != null) |
        "sc_iops{\($l),op=\"read\"} \($p.frontEndReadIops // $p.readIops | num)", "sc_iops{\($l),op=\"write\"} \($p.frontEndWriteIops // $p.writeIops | num)",
        "sc_bytes_per_second{\($l),op=\"read\"} \(($p.frontEndReadKbPerSecond // $p.readKbPerSecond | num) * 1024)",
        "sc_bytes_per_second{\($l),op=\"write\"} \(($p.frontEndWriteKbPerSecond // $p.writeKbPerSecond | num) * 1024)",
        "sc_backend_iops{\($l)} \($p.backEndTotalIops | num)",
        (if ($p.readLatency // $p.frontEndReadLatency) != null then "sc_latency_seconds{\($l),op=\"read\"} \(($p.readLatency // $p.frontEndReadLatency | num) / 1000000)" else empty end),
        (if ($p.writeLatency // $p.frontEndWriteLatency) != null then "sc_latency_seconds{\($l),op=\"write\"} \(($p.writeLatency // $p.frontEndWriteLatency | num) / 1000000)" else empty end)' "$T/r.json" >> "$OUT"
    # controller performance (CPU, memory, IOPS, latency)
    get "StorageCenter/StorageCenter/$sc/ControllerList" >/dev/null; cp "$T/r.json" "$T/ctl.json"
    for ct in $(jq -r '.[].instanceId' "$T/ctl.json"); do
      cn=$(jq -r --arg i "$ct" '.[] | select(.instanceId == $i) | .name' "$T/ctl.json")
      c=$(post "StorageCenter/ScController/$ct/GetHistoricalIoUsage" "$HF"); dbg "controller $cn GetHistoricalIoUsage" "$c"
      [ "$c" = 200 ] && jq -r --arg l "$L,controller=\"$cn\"" "$NUM"' (if type=="array" then (sort_by(.time) | .[-1]) else . end) as $p | select($p != null) |
          "sc_controller_cpu_percent{\($l)} \($p.cpuPercentUsage | num)", "sc_controller_memory_percent{\($l)} \($p.memoryPercentUsage | num)",
          "sc_controller_iops{\($l)} \($p.totalIops | num)", "sc_controller_bytes_per_second{\($l)} \(($p.totalKbPerSecond | num) * 1024)",
          "sc_controller_latency_seconds{\($l),op=\"read\"} \(($p.readLatency | num) / 1000000)",
          "sc_controller_latency_seconds{\($l),op=\"write\"} \(($p.writeLatency | num) / 1000000)"' "$T/r.json" >> "$OUT"
    done
    # array latency fallback: the busiest controller's figures, if the array call doesn't give latency
    grep -q '^sc_latency_seconds' "$OUT" || grep '^sc_controller_latency_seconds' "$OUT" | sed -E 's/^sc_controller_latency_seconds\{([^}]*),controller="[^"]*"(,op="[a-z]+")\} /sc_latency_seconds{\1\2} /' | sort -t' ' -k1,1 -u >> "$OUT"
    # volumes
    c=$(get "StorageCenter/StorageCenter/$sc/VolumeList"); dbg VolumeList "$c"; cp "$T/r.json" "$T/vols.json"
    for v in $(jq -r '.[] | select(.inRecycleBin != true) | .instanceId' "$T/vols.json"); do
      vn=$(jq -r --arg i "$v" '.[] | select(.instanceId == $i) | .name' "$T/vols.json"); VL="$L,volume=\"$vn\""
      jq -r --arg l "$VL" --arg i "$v" '.[] | select(.instanceId == $i) | "sc_volume_up{\($l)} \(if .status=="Up" then 1 else 0 end)"' "$T/vols.json" >> "$OUT"
      c=$(get "StorageCenter/ScVolume/$v/StorageUsage"); dbg "volume $vn StorageUsage" "$c"
      [ "$c" = 200 ] && jq -r --arg l "$VL" "$NUM"' "sc_volume_configured_bytes{\($l)} \(.configuredSpace | num)",
          "sc_volume_active_bytes{\($l)} \(.activeSpace | num)", "sc_volume_replay_bytes{\($l)} \(.replaySpace | num)",
          "sc_volume_disk_bytes{\($l)} \(.totalDiskSpace | num)"' "$T/r.json" >> "$OUT"
      c=$(get "StorageCenter/ScVolume/$v/ReplayList"); dbg "volume $vn ReplayList" "$c"
      [ "$c" = 200 ] && jq -r --arg l "$VL" "$TS"' [.[] | select(.active != true)] as $r |
          "sc_volume_replays{\($l)} \($r | length)",
          "sc_volume_oldest_replay_timestamp{\($l)} \([$r[] | .freezeTime | ts | select(. > 0)] | min // 0)"' "$T/r.json" >> "$OUT"
      c=$(post "StorageCenter/ScVolume/$v/GetHistoricalIoUsage" "$HF"); dbg "volume $vn GetHistoricalIoUsage" "$c"
      [ "$c" = 200 ] && jq -r --arg l "$VL" "$NUM"' (if type=="array" then (sort_by(.time) | .[-1]) else . end) as $p | select($p != null) |
          "sc_volume_iops{\($l)} \($p.totalIops // (($p.readIops|num) + ($p.writeIops|num)) | num)",
          "sc_volume_bytes_per_second{\($l)} \(($p.totalKbPerSecond // (($p.readKbPerSecond|num) + ($p.writeKbPerSecond|num)) | num) * 1024)",
          "sc_volume_latency_seconds{\($l),op=\"read\"} \(($p.readLatency | num) / 1000000)",
          "sc_volume_latency_seconds{\($l),op=\"write\"} \(($p.writeLatency | num) / 1000000)"' "$T/r.json" >> "$OUT"
      [ "$DEBUG" = "--debug" ] && [ "$v" != "$(jq -r '[.[] | select(.inRecycleBin != true)][0].instanceId' "$T/vols.json")" ] && DEBUG=quiet   # show only the first volume
    done
  done
  [ "$DEBUG" = "--debug" ] || [ "$DEBUG" = "quiet" ] && { echo; echo "== metrics that would be pushed:"; cat "$OUT"; exit 0; }
  [ -s "$OUT" ] || { log "WARNING: logged in but no data"; UP=0; }
fi
echo "sc_up $UP" >> "$OUT"; echo "sc_collector_last_run_timestamp $(date +%s)" >> "$OUT"
if curl -sf --max-time 20 -X PUT --data-binary @"$OUT" "$PG/metrics/job/compellent" >/dev/null; then
  log "pushed $(grep -c . "$OUT") metrics ($(grep -c '^sc_volume_up' "$OUT") volumes, perf: $(grep -c '^sc_volume_iops' "$OUT") volumes)"
else log "WARNING: push to $PG failed"; exit 1; fi

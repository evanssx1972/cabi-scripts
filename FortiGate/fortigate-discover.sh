#!/usr/bin/env bash
# fortigate-discover.sh - read-only probe of the HQ FortiGate REST API, to see what switch / interface / routing data
# is available before building the collector. Run on kubernetes-master-01:   bash fortigate-discover.sh [env-file]
# env file (default ./fortigate.env, chmod 600):
#   FG_URL=https://<FortiGate mgmt address>[:port]
#   FG_TOKEN=<REST API admin key>
# Prints a short summary per endpoint (paste back to Claude). Full JSON is kept in ./fg-discover/ (contains internal IPs/MACs - don't share outside IT).
set -u
ENV=${1:-./fortigate.env}; [ -r "$ENV" ] || { echo "Missing $ENV"; exit 1; }
set -a; . "$ENV"; set +a
: "${FG_URL:?FG_URL not set}"; : "${FG_TOKEN:?FG_TOKEN not set}"
command -v jq >/dev/null || { echo "jq is required (sudo apt install jq)"; exit 1; }
OUT=./fg-discover; mkdir -p "$OUT"; chmod 700 "$OUT"
EPS=(
 monitor/system/status
 "monitor/system/resource/usage?interval=1-min"
 monitor/system/ha-peer
 monitor/system/ha-checksums
 "monitor/system/interface?include_vlan=true&include_aggregate=true"
 monitor/system/link-monitor
 monitor/switch-controller/managed-switch/status
 monitor/switch-controller/managed-switch/port-stats
 monitor/switch-controller/managed-switch/port-health
 monitor/switch-controller/managed-switch/health-status
 monitor/switch-controller/managed-switch/transceivers
 monitor/switch-controller/managed-switch/faceplate-xml
 monitor/switch-controller/detected-device
 monitor/router/ipv4
 monitor/router/statistics
 monitor/router/bgp/neighbors
 monitor/router/ospf/neighbors
 monitor/virtual-wan/health-check
 monitor/virtual-wan/members
 monitor/vpn/ipsec
 cmdb/router/static
 cmdb/system/interface
)
for ep in "${EPS[@]}"; do
  f="$OUT/$(echo "${ep%%\?*}" | tr '/' '_').json"
  code=$(curl -sk --max-time 30 -o "$f" -w '%{http_code}' -H "Authorization: Bearer $FG_TOKEN" "$FG_URL/api/v2/$ep")
  echo "=== $ep  HTTP $code  $(wc -c < "$f") bytes"
  [ "$code" = 200 ] || { head -c 200 "$f"; echo; continue; }
  jq -c '
    def shape: if type=="object" then with_entries(.value |= (if type=="object" then (keys|.[0:25]) elif type=="array" then "array[\(length)]" else . end)) else . end;
    {version, build, serial, results_type: (.results|type),
     count: (if (.results|type)=="array" then (.results|length) elif (.results|type)=="object" then (.results|keys|length) else null end),
     first: (if (.results|type)=="array" then (.results[0]|shape) elif (.results|type)=="object" then (.results|to_entries|.[0:3]|from_entries|shape) else .results end)}
  ' "$f" 2>/dev/null | cut -c1-1800 || head -c 300 "$f"
done
echo "=== done. Full responses in $OUT/"

#!/usr/bin/env bash
# Full read-only export of WhatsUp Gold for the WUG -> Grafana replacement design.
# Pulls: every device (all pages), the active monitors on each device, and which group (site/VLAN) each device is in.
# Uses the same read-only "Grafana" WUG user as wug-metrics.sh (~/.config/cabi/wug.env). Nothing is changed in WUG.
# Run on kubernetes-master-01:   bash ~/scripts/wug-export.sh
# Output:                        ~/wug-export/  (devices.json, monitors.json, groups.json, group-members.json)
set -uo pipefail
. "$HOME/.config/cabi/wug.env"
read -r -a COPTS <<<"${WUG_CURL_OPTS:--k}"
OUT="$HOME/wug-export"; mkdir -p "$OUT"; cd "$OUT" || exit 1

TOKEN=$(curl -s "${COPTS[@]}" --max-time 20 -X POST "$WUG_URL/api/v1/token" --data-urlencode grant_type=password \
  --data-urlencode "username=$WUG_USER" --data-urlencode "password=$WUG_PASSWORD" | jq -r '.access_token // empty')
[ -n "$TOKEN" ] || { echo "ERROR: could not log in to $WUG_URL as $WUG_USER"; exit 1; }
get() { curl -s "${COPTS[@]}" --max-time 60 -H "Authorization: Bearer $TOKEN" "$WUG_URL/api/v1/$1"; }

# pages through a list endpoint; $1 = path (with ?), $2 = jq path to the array
pages() {
  local path=$1 arr=$2 page="" sep; [[ $path == *\?* ]] && sep="&" || sep="?"
  local tmp; tmp=$(mktemp)
  while :; do
    local r; r=$(get "${path}${sep}limit=500${page:+&pageId=$page}")
    echo "$r" | jq -c "$arr // [] | .[]" >>"$tmp" 2>/dev/null || { echo "WARN: bad reply from $path: ${r:0:200}" >&2; break; }
    page=$(echo "$r" | jq -r '.paging.nextPageId // empty')
    [ -n "$page" ] || break
  done
  jq -s . "$tmp"; rm -f "$tmp"
}

echo "1/4 devices..."
pages "device-groups/0/devices" '.data.devices' > devices.json
echo "    $(jq length devices.json) devices"

echo "2/4 groups..."
pages "device-groups/-" '.data.groups' > groups.json
echo "    $(jq length groups.json) groups"

echo "3/4 group membership (static groups only)..."
echo '[' > group-members.json; first=1
for gid in $(jq -r '.[] | select(.name | test("dynamic|Dynamic Group|Down|Discovered") | not) | .id' groups.json); do
  m=$(pages "device-groups/$gid/devices" '.data.devices' | jq -c --arg g "$gid" '[.[] | {group: $g, id}]')
  [ "$m" = "[]" ] && continue
  [ $first = 1 ] || echo ',' >> group-members.json; first=0
  echo "$m" | jq -c '.[]' | paste -sd, >> group-members.json
done
echo ']' >> group-members.json
jq . group-members.json > gm.tmp && mv gm.tmp group-members.json || echo "WARN: group-members.json not valid JSON"
echo "    $(jq length group-members.json 2>/dev/null) memberships"

echo "4/4 active monitors per device (takes a minute)..."
: > monitors.ndjson
for id in $(jq -r '.[].id' devices.json); do
  get "devices/$id/monitors/-?type=active" \
    | jq -c --arg d "$id" '(.data // [] | if type == "object" then (.activeMonitors // .monitors // []) else . end)[] | {device: $d} + .' \
    >> monitors.ndjson 2>/dev/null
done
jq -s . monitors.ndjson > monitors.json && rm -f monitors.ndjson
echo "    $(jq length monitors.json) monitors"
[ "$(jq length monitors.json)" = "0" ] && { echo "WARN: no monitors came back - sample reply for device $(jq -r '.[0].id' devices.json):";
  get "devices/$(jq -r '.[0].id' devices.json)/monitors/-?type=active" | head -c 800; echo; }

tar czf "$HOME/wug-export.tgz" -C "$HOME" wug-export
echo "Done: $HOME/wug-export.tgz"

#!/usr/bin/env bash
# One-off check of the Dell SC-series (Compellent SCv3020) REST API, before building its collector. Read-only.
#   SC_URL=https://10.10.5.14 SC_USER=svc-grafana ./sc-discover.sh          (array management IP; SCOS 7.3+ has the API built in)
#   SC_URL=https://<dsm-server>:3033 SC_USER=... ./sc-discover.sh           (or via a Dell Storage Manager Data Collector)
# Asks for the password. Prints only field names and a few values (no data is changed, nothing is stored).
set -uo pipefail
: "${SC_URL:?set SC_URL}" "${SC_USER:?set SC_USER}"
read -rs -p "Password for $SC_USER: " SC_PASS; echo
J=$(mktemp); CK=$(mktemp); trap 'rm -f "$J" "$CK"' EXIT
for ver in 4.1 4.0 3.5 3.1; do
  code=$(curl -sk --max-time 30 -o "$J" -w '%{http_code}' -c "$CK" -u "$SC_USER:$SC_PASS" -X POST \
         -H "x-dell-api-version: $ver" -H 'Content-Type: application/json' -d '{}' "$SC_URL/api/rest/ApiConnection/Login")
  echo "login with API version $ver -> HTTP $code"; [ "$code" = 200 ] && break
done
[ "$code" = 200 ] || { echo "Login failed. First 300 chars of the reply:"; head -c 300 "$J"; echo; exit 1; }
echo "API connection:"; jq -c '{apiVersion, provider, providerVersion, hostName, userName, privilege} // .' "$J" 2>/dev/null
H=(-sk --max-time 60 -b "$CK" -H "x-dell-api-version: $ver" -H 'Content-Type: application/json')
get() { curl "${H[@]}" "$SC_URL/api/rest/$1" -o "$J" -w '%{http_code}'; }
show() { echo; echo "== $1 (HTTP $2)"; jq -r 'if type=="array" then "items: \(length)", (.[0] // {} | keys | join(" ")) else (keys | join(" ")) end' "$J" 2>/dev/null | cut -c1-1500; }
c=$(get StorageCenter/StorageCenter); show "StorageCenter list" "$c"
SC=$(jq -r 'if type=="array" then .[0].instanceId else .instanceId end // empty' "$J"); echo "first Storage Center id: $SC"
jq -c 'if type=="array" then .[] else . end | {name, instanceId, serialNumber, scSerialNumber, version, status, connected}' "$J" 2>/dev/null
[ -n "$SC" ] || exit 0
c=$(get "StorageCenter/StorageCenter/$SC/StorageUsage"); show "StorageUsage (whole array)" "$c"; jq -c . "$J" | cut -c1-600
c=$(get "StorageCenter/StorageCenter/$SC/VolumeList"); show "VolumeList" "$c"; V=$(jq -r '.[0].instanceId // empty' "$J"); echo "first volume: $(jq -r '.[0].name // empty' "$J") ($V)"
[ -n "$V" ] && { c=$(get "StorageCenter/ScVolume/$V/StorageUsage"); show "Volume StorageUsage" "$c"; jq -c . "$J" | cut -c1-600; }
[ -n "$V" ] && { c=$(get "StorageCenter/ScVolume/$V/ReplayList"); show "Volume ReplayList (snapshots)" "$c"; }
c=$(get "StorageCenter/StorageCenter/$SC/StorageTypeList"); show "StorageTypeList (pools/tiers)" "$c"
c=$(get "StorageCenter/StorageCenter/$SC/ControllerList"); show "ControllerList" "$c"; jq -c '.[] | {name, status, leader}' "$J" 2>/dev/null
c=$(get "StorageCenter/StorageCenter/$SC/DiskFolderList"); show "DiskFolderList" "$c"
for p in "StorageCenter/StorageCenter/$SC/GetIoUsage" "StorageCenter/StorageCenter/$SC/IoUsage"; do
  c=$(curl "${H[@]}" -X POST -d '{}' "$SC_URL/api/rest/$p" -o "$J" -w '%{http_code}'); show "POST $p (performance)" "$c"; jq -c '.[-1] // .' "$J" 2>/dev/null | cut -c1-600
done
curl "${H[@]}" -X POST -d '{}' "$SC_URL/api/rest/ApiConnection/Logout" -o /dev/null
echo; echo "Done - paste everything above back to Claude (no passwords are shown)."

#!/usr/bin/env bash
# Finds which IO-usage (performance) call this Dell Storage Manager version supports. Read-only.
# Uses ~/.config/cabi/sc.env. Prints the HTTP code and the start of each reply.
set -uo pipefail
. "$HOME/.config/cabi/sc.env"
T=$(mktemp -d); trap 'curl -sk -b "$T/ck" -H "x-dell-api-version: 4.1" -X POST -d "{}" "$SC_URL/api/rest/ApiConnection/Logout" >/dev/null; rm -rf "$T"' EXIT
H=(-sk --max-time 60 -b "$T/ck" -H 'x-dell-api-version: 4.1' -H 'Content-Type: application/json')
curl -sk -c "$T/ck" -u "$SC_USER:$SC_PASS" -X POST -H 'x-dell-api-version: 4.1' -H 'Content-Type: application/json' -d '{}' "$SC_URL/api/rest/ApiConnection/Login" -o /dev/null
SC=$(curl "${H[@]}" "$SC_URL/api/rest/StorageCenter/StorageCenter" | jq -r '.[0].instanceId')
V=$(curl "${H[@]}" "$SC_URL/api/rest/StorageCenter/StorageCenter/$SC/VolumeList" | jq -r '[.[] | select(.inRecycleBin != true)][0].instanceId')
C=$(curl "${H[@]}" "$SC_URL/api/rest/StorageCenter/StorageCenter/$SC/ControllerList" | jq -r '.[0].instanceId')
END=$(date -u +%Y-%m-%dT%H:%M:%SZ); START=$(date -u -d '-15 min' +%Y-%m-%dT%H:%M:%SZ)
B1='{}'
B2="{\"HistoricalFilter\":{\"FilterTime\":\"Other\",\"StartTime\":\"$START\",\"EndTime\":\"$END\",\"UseCurrent\":false}}"
B3='{"HistoricalFilter":{"FilterTime":"Day"}}'
B4="{\"StartTime\":\"$START\",\"EndTime\":\"$END\"}"
try() {  # method path body-label body
  code=$(curl "${H[@]}" -X "$1" ${4:+-d "$4"} "$SC_URL/api/rest/$2" -o "$T/r" -w '%{http_code}')
  printf '%-4s %-62s %-6s HTTP %s  ' "$1" "$2" "$3" "$code"; head -c 260 "$T/r" | tr '\n' ' '; echo
}
echo "SC=$SC volume=$V controller=$C  window $START .. $END"
for obj in "StorageCenter/StorageCenter/$SC" "StorageCenter/ScVolume/$V" "StorageCenter/ScController/$C"; do
  echo "== $obj"
  try GET  "$obj/IoUsage" "" ""
  try GET  "$obj/MostRecentIoUsage" "" ""
  for m in GetIoUsage GetHistoricalIoUsage GetIoUsageReport GetStorageCenterIoUsage GetVolumeIoUsage; do
    try POST "$obj/$m" "{}" "$B1"
    try POST "$obj/$m" "Other" "$B2"
    try POST "$obj/$m" "Day" "$B3"
    try POST "$obj/$m" "Start" "$B4"
  done
done 2>&1 | grep -v 'is not a valid method' | grep -v 'HTTP 404'
echo "(calls that don't exist are hidden - anything listed above is a method this version recognises)"

#!/usr/bin/env bash
# One-off, read-only: find the EMS API calls that return antivirus/malware events WITH dates.
# Picks a machine that has av events and tries the likely URLs. Changes nothing.   ./ems-av-discover.sh
set -uo pipefail
umask 077
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/ems.env"
read -r -a COPTS <<<"${EMS_CURL_OPTS:--k}"
T=$(mktemp -d); J="$T/jar"; trap 'rm -rf "$T"' EXIT
esc() { local s=${1//\\/\\\\}; printf '%s' "${s//\"/\\\"}"; }
curl -s "${COPTS[@]}" --max-time 30 -c "$J" -o "$T/login" -H 'Content-Type: application/json' -H "Referer: $EMS_URL" -X POST "$EMS_URL/api/v1/auth/signin" \
  --data-binary @<(printf '{"name":"%s","password":"%s"}' "$(esc "$EMS_USER")" "$(esc "$EMS_PASSWORD")")
jq -e '.result.retval == 1' "$T/login" >/dev/null || { echo "login failed: $(head -c 200 "$T/login")"; exit 1; }
CSRF=$(awk '$6=="csrftoken"{print $7}' "$J")
get() { curl -s "${COPTS[@]}" --max-time 60 -b "$J" -H "Referer: $EMS_URL" -H "X-CSRFToken: $CSRF" -o "$T/out" -w '%{http_code}' "$EMS_URL$1"; }

# a machine with malware events
for off in 0 200 400 600 800; do
  get "/api/v1/endpoints/index?offset=$off&count=200" >/dev/null
  R=$(jq -c '[(.data.endpoints // .data)[] | select((.av_events_count // 0) > 0)][0] // empty | {device_id, name, uid, av_events_count, last_seen}' "$T/out")
  [ -n "$R" ] && break
done
echo "machine with av events: $R"
ID=$(jq -r '.device_id' <<<"$R"); UID_=$(jq -r '.uid' <<<"$R")
for P in "/api/v1/endpoints/$ID" "/api/v1/endpoints/get?device_id=$ID" "/api/v1/endpoints/details?device_id=$ID" \
         "/api/v1/endpoints/$ID/events?type=av" "/api/v1/endpoints/events?device_id=$ID&type=av" "/api/v1/endpoints/av_events?device_id=$ID" \
         "/api/v1/endpoints/events/index?device_id=$ID&event_type=av" "/api/v1/endpoints/$ID/av/events" "/api/v1/events/av/index?offset=0&count=5" \
         "/api/v1/events/index?offset=0&count=5&type=av" "/api/v1/quarantine_management/index?offset=0&count=5" "/api/v1/quarantine_management/files/index?offset=0&count=5" \
         "/api/v1/quarantine/files/index?offset=0&count=5" "/api/v1/endpoints/$ID/quarantined_files" "/api/v1/threats/index?offset=0&count=5" \
         "/api/v1/dashboard/top_threats" "/api/v1/endpoints/malware/index?offset=0&count=5"; do
  C=$(get "$P")
  if [ "$C" = 200 ]; then printf '%-70s HTTP 200  %s\n' "$P" "$(jq -c '.data | if type=="array" then {n: length, first: .[0]} else . end' "$T/out" 2>/dev/null | head -c 700)"
  else printf '%-70s HTTP %s\n' "$P" "$C"; fi
done
curl -s "${COPTS[@]}" --max-time 15 -b "$J" -H "Referer: $EMS_URL" -H "X-CSRFToken: $CSRF" -X POST "$EMS_URL/api/v1/auth/signout" -o /dev/null

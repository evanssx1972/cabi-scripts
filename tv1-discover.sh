#!/usr/bin/env bash
# One-off, read-only discovery of the Trend Vision One API (v3.0) for the Grafana dashboard.
# ~/.config/cabi/tv1.env:   TV1_API_KEY='...'   (optional TV1_URL=https://api.eu.xdr.trendmicro.com - found automatically if missing)
#   cd ~/scripts && ./tv1-discover.sh
set -uo pipefail
umask 077
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/tv1.env"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
call() {  # call <base> <path+query> [extra header] -> HTTP code, body in $T/out
  curl -s --max-time 60 -o "$T/out" -w '%{http_code}' -H @<(printf 'Authorization: Bearer %s\n' "$TV1_API_KEY") \
       -H 'Accept: application/json' ${3:+-H "$3"} "$1$2"; }

if [ -z "${TV1_URL:-}" ]; then
  echo "== finding the region for this key"
  for D in api.eu.xdr.trendmicro.com api.uk.xdr.trendmicro.com api.xdr.trendmicro.com api.au.xdr.trendmicro.com api.sg.xdr.trendmicro.com \
           api.in.xdr.trendmicro.com api.xdr.trendmicro.co.jp api.mea.xdr.trendmicro.com; do
    C=$(call "https://$D" "/v3.0/healthcheck/connectivity"); printf '%-32s HTTP %s\n' "$D" "$C"
    [ "$C" = 200 ] && { TV1_URL="https://$D"; break; }
  done
  [ -n "${TV1_URL:-}" ] || { echo "No region accepted the key - check it was copied fully and is enabled."; exit 1; }
  echo "Region: $TV1_URL   (add TV1_URL=$TV1_URL to tv1.env)"
fi

S=$(date -u -d '30 days ago' +%Y-%m-%dT%H:%M:%SZ); E=$(date -u +%Y-%m-%dT%H:%M:%SZ)
show() {  # show <label> <path> [header]
  local c; c=$(call "$TV1_URL" "$2" "${3:-}")
  printf '\n== %s  (HTTP %s)\n' "$1" "$c"
  jq -c '{count: (.count // .totalCount // null), next: (.nextLink != null), error: (.error.message // .error.code // null),
          fields: ((.items // .data // [.])[0] // {} | keys), first: ((.items // [])[0] // .)}' "$T/out" 2>/dev/null | head -c 1800 || head -c 300 "$T/out"
}
show "Workbench alerts (30 days)" "/v3.0/workbench/alerts?startDateTime=$S&endDateTime=$E&dateTimeTarget=createdDateTime&orderBy=createdDateTime%20desc&top=5"
show "Endpoint inventory (eiqs)" "/v3.0/eiqs/endpoints?top=10"
show "Endpoint security endpoints" "/v3.0/endpointSecurity/endpoints?top=10"
show "Security posture / risk index" "/v3.0/asrm/securityPosture"
show "High-risk devices" "/v3.0/asrm/highRiskDevices?top=5"
show "High-risk users" "/v3.0/asrm/highRiskUsers?top=5"
show "Observed attack techniques (24h)" "/v3.0/oat/detections?detectedStartDateTime=$(date -u -d '24 hours ago' +%Y-%m-%dT%H:%M:%SZ)&detectedEndDateTime=$E&top=5"
show "Suspicious objects" "/v3.0/threatintel/suspiciousObjects?top=5"

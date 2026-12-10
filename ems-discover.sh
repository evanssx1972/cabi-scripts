#!/usr/bin/env bash
# One-off, read-only discovery of the FortiClient EMS (8.0) REST API on HQ-EMS001.
# Logs in with the read-only svc-grafana account, tries the likely API paths and prints
# the HTTP status and the field names each one returns. Changes nothing in EMS.
#   ~/.config/cabi/ems.env:   EMS_URL=https://hq-ems001.cabi.org   EMS_USER=svc-grafana   EMS_PASSWORD='...'
#   cd ~/scripts && ./ems-discover.sh
set -uo pipefail
umask 077
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/ems.env"
read -r -a COPTS <<<"${EMS_CURL_OPTS:--k}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
J="$T/jar"
esc() { local s=${1//\\/\\\\}; printf '%s' "${s//\"/\\\"}"; }

echo "== login"
# JSON body goes in via process substitution so the password is not on the command line
C=$(curl -s "${COPTS[@]}" --max-time 30 -c "$J" -o "$T/login" -w '%{http_code}' -H 'Content-Type: application/json' \
     -H "Referer: $EMS_URL" -X POST "$EMS_URL/api/v1/auth/signin" \
     --data-binary @<(printf '{"name":"%s","password":"%s"}' "$(esc "$EMS_USER")" "$(esc "$EMS_PASSWORD")"))
echo "HTTP $C: $(jq -c '{result: .result, data_keys: ((.data // {}) | if type=="object" then keys else type end)}' "$T/login" 2>/dev/null || head -c 200 "$T/login")"
[ "$C" = 200 ] || { echo "Login failed - check the account, role and trusted hosts in EMS."; exit 1; }
CSRF=$(awk '$6=="csrftoken"{print $7}' "$J")
echo "cookies: $(awk '!/^#/ && NF>=7 {printf "%s ", $6}' "$J")"

get() {  # get <path>
  local c; c=$(curl -s "${COPTS[@]}" --max-time 60 -b "$J" -o "$T/out" -w '%{http_code}' \
       -H "Referer: $EMS_URL" -H "X-CSRFToken: $CSRF" "$EMS_URL$1")
  printf '%-62s HTTP %s  ' "$1" "$c"
  jq -c '{result: (.result.message // .result // null),
          total: (.data.total // .data.count // (.data | if type=="array" then length else null end) // null),
          keys: ((.data.endpoints // .data.items // .data.data // .data) | if type=="array" then (.[0] // {} | keys) elif type=="object" then keys else type end)}' \
     "$T/out" 2>/dev/null | head -c 700 || head -c 150 "$T/out"
  echo
}

echo "== system"
for P in /api/v1/system/serial_number /api/v1/system/info /api/v1/system/consts /api/v1/license/get; do get "$P"; done
echo "== endpoints"
for P in "/api/v1/endpoints/index?offset=0&count=2" "/api/v1/endpoints/list?offset=0&count=2" "/api/v1/endpoints?offset=0&count=2" \
         "/api/v1/endpoints/count" "/api/v1/endpoints/stats" "/api/v1/clients/index?offset=0&count=2"; do get "$P"; done
echo "== protection / threats"
for P in "/api/v1/dashboard/endpoint_alerts" "/api/v1/dashboard/stats" "/api/v1/quarantine/index?offset=0&count=2" \
         "/api/v1/endpoints/av/index?offset=0&count=2" "/api/v1/vulnerability/summary" "/api/v1/vulnerabilities/index?offset=0&count=2" \
         "/api/v1/software_inventory/index?offset=0&count=2" "/api/v1/workgroups/index"; do get "$P"; done
echo "== API documentation on the server"
for P in /api/v1/docs/ /api/docs/ /api/v1/swagger.json /swagger/ /api/v1/schema/; do get "$P"; done

echo "== first endpoint record (full, for field names)"
for P in "/api/v1/endpoints/index?offset=0&count=1" "/api/v1/endpoints/list?offset=0&count=1"; do
  curl -s "${COPTS[@]}" --max-time 60 -b "$J" -H "Referer: $EMS_URL" -H "X-CSRFToken: $CSRF" "$EMS_URL$P" -o "$T/e"
  jq -e '.data' "$T/e" >/dev/null 2>&1 && { jq -c '(.data.endpoints // .data.items // .data)[0]? // .data' "$T/e" | head -c 3000; echo; break; }
done
curl -s "${COPTS[@]}" --max-time 15 -b "$J" -H "Referer: $EMS_URL" -H "X-CSRFToken: $CSRF" -X POST "$EMS_URL/api/v1/auth/signout" -o /dev/null

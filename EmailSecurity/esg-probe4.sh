#!/usr/bin/env bash
# esg-probe4.sh - read-only: message totals via HAL, saved searches (reports need one), one masked threat row.
set -u
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/esg.env"; U=${ESG_URL%/}/api/v2; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
TOK=$(curl -sk --max-time 30 -H 'Content-Type: application/json' -X POST "$U/login" \
      --data-binary @<(jq -cn --arg u "$ESG_USER" --arg p "${ESG_KEY:-$ESG_PASS}" '{username:$u,password:$p}') | jq -r '.token // empty')
[ -n "$TOK" ] || { echo "login failed"; exit 1; }
get() { curl -sk --max-time 90 -o "$T/r" -w '%{http_code}' -H "X-ESG-Auth-Token: $TOK" -H "X-Switch-User: ${ESG_SWITCH_USER:-}" -H "Accept: ${2:-application/hal+json}" "$U$1"; }
MASK='def m: walk(if type=="string" then (if test("@") then "<email>" elif test("^[0-9]{1,3}(\\.[0-9]{1,3}){3}$") then "<ip>" else .[0:40] end) else . end);'
echo "== message totals (HAL, last 24h)"
for t in all clean rejects threats threats_and_rejects; do
  c=$(get "/message?date_range=last_24_hours&type=$t&itemsPerPage=1"); echo "-- $t HTTP $c  $(jq -c 'del(._embedded) | ._links |= (keys)' "$T/r" 2>/dev/null | cut -c1-300)"
done
c=$(get "/message?date_range=last_hour&type=threats&itemsPerPage=1"); echo "-- threats last_hour HTTP $c  $(jq -c 'del(._embedded,._links)' "$T/r" 2>/dev/null)"
echo "== one threat row (masked)"
c=$(get "/message?date_range=last_24_hours&type=threats&itemsPerPage=2" application/json); jq -c "$MASK"' m | .[0]' "$T/r" | cut -c1-1500
echo "== saved searches (reports need one)"
c=$(get "/saved-search?itemsPerPage=50" application/json); echo "HTTP $c"; jq -c "$MASK"' m | .[] | {id, name, keys: keys}' "$T/r" 2>/dev/null | head -20
SID=$(jq -r '.[0].id // empty' "$T/r" 2>/dev/null)
if [ -n "$SID" ]; then for r in summary mta-statistics; do c=$(get "/report/$r?search=$SID" application/json); echo "-- report $r?search=$SID HTTP $c"; jq -c "$MASK"' m' "$T/r" 2>/dev/null | cut -c1-900; done; fi
echo "== saved-search create schema (fields a search can hold)"

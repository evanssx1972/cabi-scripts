#!/usr/bin/env bash
# esg-probe3.sh - read-only: shape of the Libraesva reports and message counts. Email addresses/IPs/subjects are masked.
set -u
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/esg.env"; U=${ESG_URL%/}/api/v2; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
TOK=$(curl -sk --max-time 30 -H 'Content-Type: application/json' -X POST "$U/login" \
      --data-binary @<(jq -cn --arg u "$ESG_USER" --arg p "${ESG_KEY:-$ESG_PASS}" '{username:$u,password:$p}') | jq -r '.token // empty')
[ -n "$TOK" ] || { echo "login failed"; exit 1; }
get() { curl -sk --max-time 90 -o "$T/r" -w '%{http_code}' -H "X-ESG-Auth-Token: $TOK" -H "X-Switch-User: ${ESG_SWITCH_USER:-}" -H 'Accept: application/json' "$U$1"; }
MASK='def m: walk(if type=="string" then (if test("@") then "<email>" elif test("^[0-9]{1,3}(\\.[0-9]{1,3}){3}$") then "<ip>" else .[0:40] end) else . end);'
shape() { jq -c "$MASK"' m | if type=="array" then {array: length, first: .[0]} elif type=="object" then with_entries(.value |= (if type=="array" then {array: length, first: .[0]} else . end)) else . end' "$T/r" 2>/dev/null | cut -c1-900; }
echo "== reports"
for r in summary total-messages-by-date mta-statistics most-targeted-recipients top-sender-domains-by-quantity top-mail-relays spam-rules-hits ai-classifier-statistics; do
  c=$(get "/report/$r"); echo "-- $r  HTTP $c"; [ "$c" = 200 ] && shape || head -c 200 "$T/r"; echo
done
echo "== message counts (last 24h) - top-level keys show where the total is"
for t in all clean rejects threats; do
  c=$(get "/message?date_range=last_24_hours&type=$t&itemsPerPage=1"); echo "-- type=$t HTTP $c  $(jq -c "$MASK"' m | del(.["hydra:member"], .member, ._embedded) ' "$T/r" 2>/dev/null | cut -c1-400)"
done
c=$(get "/message?date_range=last_24_hours&type=threats&itemsPerPage=3"); echo "-- one threat (masked)  HTTP $c"; jq -c "$MASK"' m | (.["hydra:member"] // .member // ._embedded.item // ._embedded // .)' "$T/r" | cut -c1-1200
for p in /account-takeover-protection/mail-intercept /licensing/license "/quarantine/release-request-entry?itemsPerPage=1"; do
  c=$(get "$p"); echo "-- $p HTTP $c"; shape; echo
done

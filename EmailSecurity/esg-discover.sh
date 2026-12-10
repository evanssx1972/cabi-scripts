#!/usr/bin/env bash
# esg-discover.sh - read-only probe of the Libraesva Email Security Gateway API (v2), to see what it offers before building
# a collector. Run on kubernetes-master-01:  bash esg-discover.sh
# Needs ~/.config/cabi/esg.env (chmod 600):  ESG_URL=https://<ESG host>  and either ESG_USER=<API user> ESG_PASS=<password>
#   or, for an API User:  ESG_USER=<api user>  ESG_KEY=<its API key>  ESG_SWITCH_USER=<ESG user whose rights it uses>
# Prints the API's endpoint list and the HTTP status of a few likely ones (counts and field names only).
set -u
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/esg.env"; U=${ESG_URL%/}; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
# Libraesva: POST /api/v2/login -> token, then header X-ESG-Auth-Token on every call. An API User (User Management > API Users)
# logs in with its API key and must also send X-Switch-User = the ESG user whose permissions it borrows (403 without it).
ESG_PASS=${ESG_PASS:-${ESG_KEY:-}}
if [ -n "${ESG_USER:-}" ]; then
  echo "== login as $ESG_USER"
  for body in '{username:$u,password:$p}' '{username:$u,apiKey:$p}' '{username:$u,api_key:$p}'; do
    c=$(curl -sk --max-time 30 -o "$T/login" -w '%{http_code}' -H 'Content-Type: application/json' -H 'Accept: application/json' \
        -X POST "$U/api/v2/login" --data-binary @<(jq -cn --arg u "$ESG_USER" --arg p "$ESG_PASS" "$body"))
    echo "  /api/v2/login with $(sed 's/:\$[a-z]//g' <<<"$body") -> HTTP $c   reply keys: $(jq -c 'keys' "$T/login" 2>/dev/null | head -c 200)"
    ESG_TOKEN=$(jq -r '.token // .apiToken // .api_token // .access_token // empty' "$T/login" 2>/dev/null)
    [ -n "$ESG_TOKEN" ] && break
  done
  [ -n "$ESG_TOKEN" ] || { echo "  no token in the reply: $(head -c 300 "$T/login")"; exit 1; }
fi
AUTH="X-ESG-Auth-Token: $ESG_TOKEN"
SW=(); [ -n "${ESG_SWITCH_USER:-}" ] && SW=(-H "X-Switch-User: $ESG_SWITCH_USER")
curl() { command curl "$@" "${SW[@]}"; }   # every API call below also sends X-Switch-User
c=$(curl -sk --max-time 20 -o "$T/r" -w '%{http_code}' -H "$AUTH" -H 'Accept: application/hal+json' "$U/api/v2/")
echo "== /api/v2/ with X-ESG-Auth-Token -> HTTP $c"
echo "== API description"
for p in /api/v2/docs.jsonopenapi /api/v2/docs.json /api/v2/docs.jsonld /api/v2/openapi.json /api/v2/swagger.json /api/v2/doc.json /api/docs.json /api/v2/docs; do
  c=$(curl -sk --max-time 20 -o "$T/spec" -w '%{http_code}' -H "$AUTH" -H 'Accept: application/vnd.openapi+json, application/json' "$U$p")
  if [ "$c" = 200 ] && jq -e '.paths' "$T/spec" >/dev/null 2>&1; then echo "  spec at $p"; SPEC=1; break; fi
done
if [ -n "${SPEC:-}" ]; then
  jq -r '.paths | to_entries[] | "\(.key)  \(.value | keys | map(ascii_upcase) | join(","))"' "$T/spec" | sed 's/^/  /' | head -150
else
  echo "  no OpenAPI spec at the usual paths; /api/v2/ itself (HAL links):"; jq -r '._links // . | keys[]?' "$T/r" 2>/dev/null | head -80 | sed 's/^/    /' || head -c 800 "$T/r"; echo
fi
echo "== a few likely endpoints (status, item count, field names)"
for p in statistics stats reports dashboard quarantine messages message-logs logs mail-logs domains users system/info system/status cluster/status license version; do
  c=$(curl -sk --max-time 30 -o "$T/x" -w '%{http_code}' -H "$AUTH" -H 'Accept: application/hal+json, application/json' "$U/api/v2/$p")
  [ "$c" = 404 ] && continue
  printf '  %-16s HTTP %s  ' "$p" "$c"
  jq -c 'if type=="array" then {items: length, fields: (.[0] | keys? // [])} elif type=="object" then
         {keys: (keys | .[0:20]), items: ((.["hydra:member"] // ._embedded.items // .items // .data // .results // []) | length),
          fields: (((.["hydra:member"] // ._embedded.items // .items // .data // .results // [])[0] | keys?) // [])} else . end' "$T/x" 2>/dev/null | cut -c1-400 || head -c 150 "$T/x"
  echo
done

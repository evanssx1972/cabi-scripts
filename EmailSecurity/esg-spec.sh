#!/usr/bin/env bash
# esg-spec.sh - logs in to the Libraesva ESG API and looks for its endpoint list (OpenAPI). Read-only; prints paths and codes only.
set -u
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/esg.env"; U=${ESG_URL%/}; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
TOK=$(curl -sk --max-time 30 -H 'Content-Type: application/json' -X POST "$U/api/v2/login" \
      --data-binary @<(jq -cn --arg u "$ESG_USER" --arg p "${ESG_KEY:-$ESG_PASS}" '{username:$u,password:$p}') | jq -r '.token // empty')
[ -n "$TOK" ] || { echo "login failed"; exit 1; }
H=(-H "X-ESG-Auth-Token: $TOK" -H "X-Switch-User: ${ESG_SWITCH_USER:-}")
FOUND=
for p in "/api/v2/docs.jsonopenapi?spec_version=3" /api/v2/docs.jsonopenapi /api/v2/docs.json "/api/v2/docs.json?spec_version=3" /api/v2/docs.jsonld \
         /api/v2/docs /api/v2/index.jsonopenapi /api/v2.jsonopenapi /api/v2/openapi.json /api/v2/swagger.json /api/v2/doc.json /api/doc.json /api/v2/doc; do
  for A in 'application/vnd.openapi+json' 'application/json' 'text/html'; do
    c=$(curl -sk --max-time 30 -o "$T/s" -w '%{http_code}' "${H[@]}" -H "Accept: $A" "$U$p")
    printf '  %-45s %-30s HTTP %s  %s bytes\n' "$p" "$A" "$c" "$(wc -c < "$T/s")"
    if [ "$c" = 200 ]; then
      if jq -e '.paths' "$T/s" >/dev/null 2>&1; then cp "$T/s" "$T/spec.json"; FOUND=$p; break 2; fi
      # Swagger UI page: API Platform embeds the spec in <script id="swagger-data">
      sed -n 's/.*<script id="swagger-data" type="application\/json">\(.*\)<\/script>.*/\1/p' "$T/s" | head -1 > "$T/sd"
      if [ -s "$T/sd" ] && jq -e '.spec.paths' "$T/sd" >/dev/null 2>&1; then jq '.spec' "$T/sd" > "$T/spec.json"; FOUND="$p (embedded)"; break 2; fi
    fi
  done
done
if [ -n "$FOUND" ]; then
  echo "== spec found at $FOUND - GET endpoints:"
  jq -r '.paths | to_entries[] | select(.value.get) | "  \(.key)   \(.value.get.summary // "" | .[0:70])"' "$T/spec.json" | head -200
  cp "$T/spec.json" ./esg-openapi.json; echo "(saved ./esg-openapi.json)"
else echo "== no spec found"; fi

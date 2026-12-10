#!/usr/bin/env bash
# Imports (or overwrites) a Grafana dashboard JSON file through the Grafana API - no clicking through Import.
#   ~/scripts/import-dashboard.sh <dashboard.json> ["Folder title"]
#   e.g. ~/scripts/import-dashboard.sh ~/scripts/server-estate-dashboard.json "4. Servers, network & backups"
# Needs ~/.config/cabi/grafana.env (chmod 600):
#   GRAFANA_URL=https://internal-grafana.cabi.org
#   GRAFANA_TOKEN=glsa_...        # Administration > Users and access > Service accounts > add (role Editor) > Add token
#   # CURL_OPTS=-k                # only if the master doesn't trust the Grafana certificate
# Keeps the dashboard's uid, so it overwrites the existing copy. Without a folder it goes into the folder of the existing copy (or General).
set -euo pipefail
F="${1:?usage: import-dashboard.sh <dashboard.json> [\"Folder title\"]}"; FOLDER="${2:-}"
ENV="${CABI_ENV_DIR:-$HOME/.config/cabi}/grafana.env"
[ -s "$ENV" ] || { echo "Missing $ENV (GRAFANA_URL, GRAFANA_TOKEN)"; exit 1; }
set -a; . "$ENV"; set +a
: "${GRAFANA_URL:?}" "${GRAFANA_TOKEN:?}"
G() { curl -sS ${CURL_OPTS:-} -H "Authorization: Bearer $GRAFANA_TOKEN" -H 'Content-Type: application/json' "$@"; }
UID_=$(jq -r '.uid' "$F"); TITLE=$(jq -r '.title' "$F")
FUID=""
if [ -n "$FOLDER" ]; then
  FUID=$(G "$GRAFANA_URL/api/folders?limit=1000" | jq -r --arg t "$FOLDER" '.[] | select(.title==$t) | .uid' | head -1)
  [ -n "$FUID" ] || { echo "Folder '$FOLDER' not found. Folders:"; G "$GRAFANA_URL/api/folders?limit=1000" | jq -r '.[].title'; exit 1; }
else
  FUID=$(G "$GRAFANA_URL/api/dashboards/uid/$UID_" | jq -r '.meta.folderUid // empty' 2>/dev/null || true)
fi
jq --arg f "$FUID" '{dashboard: (. + {id: null}), overwrite: true, message: "imported by import-dashboard.sh"} + (if $f == "" then {} else {folderUid: $f} end)' "$F" \
  | G -X POST "$GRAFANA_URL/api/dashboards/db" -d @- > /tmp/import-dashboard.out
if grep -q '"status":"success"' /tmp/import-dashboard.out; then echo "OK: '$TITLE' (uid $UID_) -> $GRAFANA_URL$(jq -r .url /tmp/import-dashboard.out)"
else echo "FAILED importing '$TITLE' (uid $UID_). Grafana said:"; cat /tmp/import-dashboard.out; echo
     echo "  403 / 'access denied' / 'already exists' = the token's service account can't see that folder - give it the Admin role."; exit 1; fi

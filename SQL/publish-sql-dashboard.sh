#!/usr/bin/env bash
# Imports the SQL Server dashboard (uid cabi-sqlserver) into the Archive folder (where all source dashboards live)
# and gives the DBA team View access to it (and only it).
#   ~/scripts/sql/publish-sql-dashboard.sh [ "Grafana team name" ]       default team: DBA
# The team must exist in Grafana (Administration > Users and access > Teams; or grafana-team-sync.sh from an AD group).
# Needs ~/.config/cabi/grafana.env and ~/scripts/import-dashboard.sh.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
TEAM="${1:-DBA}"
JSON="$DIR/sqlserver-dashboard.json"
[ -s "$JSON" ] || { echo "Missing $JSON - run: python3 $DIR/build_sql_dashboard.py"; exit 1; }
~/scripts/import-dashboard.sh "$JSON" "Archive"

set -a; . "${CABI_ENV_DIR:-$HOME/.config/cabi}/grafana.env"; set +a
G() { curl -sS ${CURL_OPTS:-} -H "Authorization: Bearer $GRAFANA_TOKEN" -H 'Content-Type: application/json' "$@"; }
TID=$(G "$GRAFANA_URL/api/teams/search?name=$(printf %s "$TEAM" | jq -sRr @uri)" | jq -r '.teams[0].id // empty')
if [ -z "$TID" ]; then
  echo "Grafana team '$TEAM' not found - dashboard imported, but only people with Archive access can open it."
  echo "Create the team (or sync it from AD), then re-run: $0 \"<team name>\""; exit 0
fi
R=$(G -X POST "$GRAFANA_URL/api/access-control/dashboards/cabi-sqlserver/teams/$TID" -d '{"permission":"View"}')
if echo "$R" | grep -qi 'permission updated\|"message":"Permission'; then
  echo "OK: team '$TEAM' can view $GRAFANA_URL/d/cabi-sqlserver"
else
  echo "Could not set the team permission: $R"
  echo "Set it by hand: open the dashboard > Settings > Permissions > Add a permission > Team '$TEAM' > View."
fi

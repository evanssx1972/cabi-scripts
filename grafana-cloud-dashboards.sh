#!/usr/bin/env bash
# Uploads the keep-alive dashboards to Grafana Cloud (folder CABI). Safe to re-run: overwrites them.
#   ./grafana-cloud-dashboards.sh            (asks for the service account token; JSON files in the same folder)
#   ./grafana-cloud-dashboards.sh --home     also make "Kubernetes on-prem - keep-alive" the home dashboard
set -uo pipefail
GC_URL=${GC_URL:-https://serenestingray2452.grafana.net}
DIR=$(cd "$(dirname "$0")" && pwd); FOLDER_UID=cabi
FILES=(cloud-k8s-dashboard.json cloud-aks-dashboard.json)
for f in "${FILES[@]}"; do [ -f "$DIR/$f" ] || { echo "Missing $DIR/$f - copy it next to this script"; exit 1; }; done
[ -n "${GC_TOKEN:-}" ] || { read -rs -p "Grafana Cloud service account token: " GC_TOKEN; echo; }
B=$(mktemp); P=$(mktemp); trap 'rm -f "$B" "$P"' EXIT; CODE=000
api() {  # api METHOD PATH [BODYFILE] -> HTTP code in $CODE, response body in $B
  local m=$1 p=$2 f=${3:-}
  CODE=$(curl -s -o "$B" -w '%{http_code}' -X "$m" "$GC_URL$p" -H @<(printf 'Authorization: Bearer %s\n' "$GC_TOKEN") \
         -H 'Content-Type: application/json' ${f:+--data-binary @"$f"}); }
ok() { case "$CODE" in 2*) echo "  OK ($CODE) $1";; *) echo "  FAILED ($CODE): $(head -c 300 "$B")"; return 1;; esac; }

echo "== folder CABI"
api GET "/api/folders/$FOLDER_UID"
if [ "$CODE" != 200 ]; then jq -cn --arg u "$FOLDER_UID" '{uid:$u,title:"CABI"}' > "$P"; api POST /api/folders "$P"; ok "" || exit 1; else echo "  exists"; fi

for f in "${FILES[@]}"; do
  echo "== $(jq -r .title "$DIR/$f")"
  jq -c --arg fu "$FOLDER_UID" '{dashboard: (. + {id: null}), folderUid: $fu, overwrite: true, message: "grafana-cloud-dashboards.sh"}' "$DIR/$f" > "$P"
  api POST /api/dashboards/db "$P"; ok "$GC_URL$(jq -r '.url // empty' "$B")"
done

if [ "${1:-}" = "--home" ]; then
  echo "== home dashboard"
  echo '{"homeDashboardUID":"cabi-cloud-k8s"}' > "$P"; api PATCH /api/org/preferences "$P"; ok "(everyone in the org)"
fi
echo
echo "Panels show 'no data' for up to 5 minutes after the cabi-cloud-keepalive rules are first applied on-prem."

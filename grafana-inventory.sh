#!/usr/bin/env bash
# Read-only: lists every Grafana dashboard and folder, to plan a reorganisation. Changes nothing.
#   ~/scripts/grafana-inventory.sh            prints a summary and writes two CSV files to ~/grafana-inventory/
# Output:
#   dashboards-<date>.csv  folder, title, uid, link, tags, panels, data sources, version, last changed (and by whom),
#                          created, provisioned (managed by Helm - can't be moved in the UI)
#   folders-<date>.csv     folder, who can see / edit it (teams, users, roles), number of dashboards
# Uses the local Grafana "admin" account (password read from the Kubernetes secret, never printed), like grafana-organise.sh.
set -uo pipefail
G=${GRAFANA_URL:-https://internal-grafana.cabi.org}
OUT=${OUT_DIR:-$HOME/grafana-inventory}; mkdir -p "$OUT"; D=$(date +%Y-%m-%d)
PW=$(kubectl -n monitoring get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
api() { curl -s --max-time 30 -K <(printf 'user = "admin:%s"\n' "$PW") -H 'Content-Type: application/json' "$G$1"; }
[ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -K <(printf 'user = "admin:%s"\n' "$PW") "$G/api/user")" = 200 ] \
  || { echo "Cannot log in to Grafana as admin at $G - stopping."; exit 1; }

echo "== Reading dashboards from $G"
api "/api/search?type=dash-db&limit=5000" > "$T/search.json"
N=$(jq length "$T/search.json"); i=0
: > "$T/dash.jsonl"
for uid in $(jq -r '.[].uid' "$T/search.json"); do
  i=$((i+1)); printf '\r  %d / %d' "$i" "$N" >&2
  api "/api/dashboards/uid/$uid" | jq -c --arg uid "$uid" '
    def allpanels: (.panels // []) | map(., (.panels // [])[]) ;
    {uid: $uid,
     title: .dashboard.title,
     folder: (.meta.folderTitle // "General"),
     url: .meta.url,
     tags: ((.dashboard.tags // []) | join(" ")),
     panels: (.dashboard | allpanels | map(select(.type != "row")) | length),
     datasources: ([.dashboard | allpanels[] | (.datasource.type? // (if (.datasource|type) == "string" then .datasource else empty end)),
                    (.targets // [])[].datasource.type?] | map(select(. != null and . != "" and . != "-- Grafana --"
                    and . != "datasource")) | unique | join(" ")),
     version: .meta.version,
     updated: (.meta.updated // "" | .[0:16] | sub("T";" ")),
     updated_by: (.meta.updatedBy // ""),
     created: (.meta.created // "" | .[0:10]),
     provisioned: (.meta.provisioned // false)}' >> "$T/dash.jsonl"
done
echo >&2

jq -rs --arg g "$G" '
  (["folder","title","uid","link","tags","panels","datasources","version","updated","updated_by","created","provisioned"] | @csv),
  (sort_by(.folder, .title)[] | [.folder, .title, .uid, ($g + .url), .tags, .panels, .datasources, .version, .updated, .updated_by, .created, .provisioned] | @csv)
' "$T/dash.jsonl" > "$OUT/dashboards-$D.csv"

echo "== Reading folders and permissions"
api "/api/folders?limit=1000" > "$T/folders.json"
: > "$T/folders.jsonl"
for fuid in $(jq -r '.[].uid' "$T/folders.json"); do
  ft=$(jq -r --arg u "$fuid" '.[] | select(.uid == $u) | .title' "$T/folders.json")
  api "/api/folders/$fuid/permissions" | jq -c --arg t "$ft" --arg u "$fuid" --slurpfile d <(jq -s . "$T/dash.jsonl") '
    {folder: $t, uid: $u, dashboards: ($d[0] | map(select(.folder == $t)) | length),
     access: ([.[] | ((if (.teamId // 0) > 0 then "team " + .team elif (.userId // 0) > 0 then "user " + (.userLogin // .userEmail)
                       elif .role then "role " + .role else "?" end) + " = " + (.permissionName // (.permission|tostring)))] | join("; "))}' >> "$T/folders.jsonl"
done
jq -s 'map(select(.folder == "General")) | length' "$T/dash.jsonl" | { read -r n; [ "$n" -gt 0 ] && \
  jq -cn --argjson n "$n" '{folder: "General", uid: "", dashboards: $n, access: "default: everyone in the org"}' >> "$T/folders.jsonl"; true; }
jq -rs '(["folder","uid","dashboards","who can access"] | @csv), (sort_by(.folder)[] | [.folder, .uid, .dashboards, .access] | @csv)' \
  "$T/folders.jsonl" > "$OUT/folders-$D.csv"

echo
echo "== Dashboards by folder"
jq -rs 'group_by(.folder)[] | "\n\(.[0].folder)  (\(length))", (sort_by(.title)[] | "   \(.title)   [/d/\(.uid)]\(if .provisioned then "  (provisioned)" else "" end)")' "$T/dash.jsonl"
echo
echo "== Folder access"
jq -rs 'sort_by(.folder)[] | "  \(.folder) (\(.dashboards)): \(.access)"' "$T/folders.jsonl"
echo
echo "== Things to look at"
jq -rs '
  (map(select(.folder == "General")) | if length > 0 then "  \(length) dashboard(s) in General: \(map(.title) | join(", "))" else empty end),
  (group_by(.title) | map(select(length > 1)) | .[] | "  Same title twice: \(.[0].title) (\(map(.folder + " /d/" + .uid) | join(", ")))"),
  (map(select(.updated != "" and .updated < (now - 90*86400 | strftime("%Y-%m-%d"))))
     | if length > 0 then "  Not changed for 90+ days: \(map(.title) | join(", "))" else empty end),
  (map(select(.panels == 0)) | if length > 0 then "  Empty dashboards: \(map(.title) | join(", "))" else empty end)
' "$T/dash.jsonl"
echo
echo "Total: $N dashboards. Files:"
echo "  $OUT/dashboards-$D.csv"
echo "  $OUT/folders-$D.csv"
echo "Copy to your PC:  scp its@kubernetes-master-01:grafana-inventory/*-$D.csv C:\\scripts\\"

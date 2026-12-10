#!/usr/bin/env bash
# Read-only: exports every dashboard's panels (title, type, current description, queries) from the live Grafana,
# so plain-English descriptions and "how to read this dashboard" guides can be written for them. Changes nothing.
#   bash grafana-panels-export.sh      -> ~/grafana-guides/panels.json  (copy to C:\scripts\Guides)
set -uo pipefail
G=${GRAFANA_URL:-https://internal-grafana.cabi.org}; OUT=$HOME/grafana-guides; mkdir -p "$OUT"
PW=$(kubectl -n monitoring get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)
api() { curl -s --max-time 30 -K <(printf 'user = "admin:%s"\n' "$PW") "$G$1"; }
api "/api/search?type=dash-db&limit=5000" > "$OUT/search.json"
N=$(jq length "$OUT/search.json"); i=0; : > "$OUT/panels.jsonl"
for uid in $(jq -r '.[].uid' "$OUT/search.json"); do
  i=$((i+1)); printf '\r  %d / %d' "$i" "$N" >&2
  api "/api/dashboards/uid/$uid" | jq -c --arg uid "$uid" '
    def allpanels: (.panels // []) | map(., (.panels // [])[]);
    {uid: $uid, title: .dashboard.title, folder: (.meta.folderTitle // "General"), tags: (.dashboard.tags // []),
     description: (.dashboard.description // ""), version: .meta.version, provisioned: (.meta.provisioned // false),
     variables: [(.dashboard.templating.list // [])[] | .name],
     panels: [.dashboard | allpanels[] | {id, type, title: (.title // ""), description: (.description // ""),
              queries: [(.targets // [])[] | (.expr // .rawSql // .query // .url // .filterExpression // empty) | tostring | .[0:400]],
              text: (if .type == "text" then (.options.content // "" | .[0:600]) else null end)}]}' >> "$OUT/panels.jsonl"
done
echo >&2
jq -s '.' "$OUT/panels.jsonl" > "$OUT/panels.json"; rm -f "$OUT/panels.jsonl" "$OUT/search.json"
jq -r '"\(length) dashboards, \([.[].panels | length] | add) panels, \([.[].panels[] | select(.type != "row" and .type != "text" and .description == "")] | length) panels with no description"' "$OUT/panels.json"
echo "Copy to your PC:   scp its@kubernetes-master-01:grafana-guides/panels.json C:\\scripts\\Guides\\"

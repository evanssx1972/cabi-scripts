#!/usr/bin/env bash
# READ-ONLY: where do the NOC "Firing now (newest first)" and "What fired when" panels come from, and what do they query?
# Run on kubernetes-master-01 as its:  bash find-noc-alert-panels.sh
set -uo pipefail
set -a; source ~/.config/cabi/grafana.env; set +a
G=${GRAFANA_URL:-https://internal-grafana.cabi.org}; H=(-s -H "Authorization: Bearer $GRAFANA_TOKEN")
echo "== NOC hub definition (tabs and their source dashboards)"
grep -n 'tab_from\|HUB *=' ~/hubs/hubs/noc.py
echo
echo "== Dashboards holding the two panels"
for uid in $(curl "${H[@]}" "$G/api/search?type=dash-db&limit=5000" | jq -r '.[].uid'); do
  curl "${H[@]}" "$G/api/dashboards/uid/$uid" | jq -r --arg uid "$uid" '
    .meta.folderTitle as $f | .dashboard.title as $t |
    [.dashboard.panels[]?, (.dashboard.panels[]?.panels[]?)] | .[] |
    select(.title|test("^(Firing now|What fired when)")) |
    "\n[\($uid)]  \($t)   (folder: \($f))\n  panel id=\(.id)  type=\(.type)  title=\(.title)  h=\(.gridPos.h) w=\(.gridPos.w)\n" +
    ([.targets[]? | "  query \(.refId): \(.expr // .url // "-")"] | join("\n")) +
    "\n  transformations: \([.transformations[]?.id] | join(", "))\n  noValue: \(.fieldConfig.defaults.noValue // "-")"'
done

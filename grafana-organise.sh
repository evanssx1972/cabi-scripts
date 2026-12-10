#!/usr/bin/env bash
# Puts every CABI dashboard in the right folder and sets who can see each folder.  (v3, 3 Dec 2026: read-all teams)
#   ~/scripts/grafana-organise.sh            show what would change (changes nothing)
#   ~/scripts/grafana-organise.sh --apply    make the changes
# Uses the local Grafana "admin" account (password read from the Kubernetes secret, never printed).
# Safe to re-run: anything already right is reported "ok". Dashboards are matched by uid, so renames don't break it.
# Dashboards provisioned by Helm (folders "Kubernetes (new)", "Kubernetes", "Apps & Infrastructure") are not moved -
# their folder comes from the Helm values - but their folders' permissions are still set here.
set -uo pipefail
APPLY=${1:-}
G=${GRAFANA_URL:-https://internal-grafana.cabi.org}
PW=$(kubectl -n monitoring get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)
api() { curl -s --max-time 30 -K <(printf 'user = "admin:%s"\n' "$PW") -H 'Content-Type: application/json' "$@"; }
[ "$(api -o /dev/null -w '%{http_code}' "$G/api/user")" = 200 ] || { echo "Cannot log in to Grafana as admin - stopping."; exit 1; }
DO() { [ "$APPLY" = "--apply" ]; }
CHANGES=0; chg() { CHANGES=$((CHANGES+1)); }

# ---------------------------------------------------------------- settings: edit these
# Teams: name | members (Grafana login or email, space separated). People only appear after their first Microsoft sign-in;
# anyone not found yet is listed and skipped - run again later. Existing members are never removed.
read -r -d '' TEAMS <<'EOF'
Platform|
Security|j.brown@cabi.org k.duffy@cabi.org
Helpdesk|
Management|
Senior Management|
EOF
# Teams that can VIEW every folder (read-only) - including folders added later and folders not listed below.
# Members of "Senior Management" come from AD group Grafana-SeniorMgmt (grafana-team-sync.sh, every 10 min).
READ_ALL_TEAMS=("Senior Management")

# Folders: title | uid for new folders | who can access (comma separated: everyone=View, team:<name>=View|Edit|Admin)
# Platform always gets Edit. "everyone" = every signed-in user and anonymous visitors (role Viewer).
read -r -d '' FOLDERS <<'EOF'
0. Management|cabi-mgmt|team:Management=View
1. Start here|cabi-start|everyone=View
2. Apps & releases|cabi-apps|everyone=View
3. Kubernetes & AKS|cabi-k8s|
4. Servers, network & backups|cabi-servers|
5. Security|cabi-security|team:Security=Edit
6. Helpdesk|cabi-helpdesk|team:Helpdesk=View,team:Security=View
7. Monitoring admin|cabi-monitoring|
Kubernetes (new)||everyone=View
Kubernetes||
Apps & Infrastructure||
EOF

# Dashboard uid -> folder title (dashboards not listed are left where they are)
read -r -d '' PLACE <<'EOF'
cabi-director|0. Management
cabi-workplan|0. Management
cabi-aks-cost|0. Management
cabi-dev-status|1. Start here
cabi-overview|1. Start here
cabi-jobs|2. Apps & releases
cabi-nginx|2. Apps & releases
cabi-rabbitmq|2. Apps & releases
cabi-releases|2. Apps & releases
cabi-seq|2. Apps & releases
cabi-uptimerobot|2. Apps & releases
cabi-k8s-health|3. Kubernetes & AKS
cabi-aks-health|3. Kubernetes & AKS
cabi-aks-perf|3. Kubernetes & AKS
cabi-aks-changes|3. Kubernetes & AKS
cabi-upgrade|3. Kubernetes & AKS
k8s-maintenance|3. Kubernetes & AKS
cabi-windows|4. Servers, network & backups
cabi-vmware|4. Servers, network & backups
cabi-wug|4. Servers, network & backups
cabi-backups|4. Servers, network & backups
cabi-uptimerobot-ops|4. Servers, network & backups
cabi-ms-security|5. Security
cabi-tv1|5. Security
cabi-forticlient|5. Security
cabi-fortianalyzer|5. Security
cabi-kev|5. Security
cabi-freshservice|6. Helpdesk
cabi-alerts|7. Monitoring admin
cabi-grafana-usage|7. Monitoring admin
EOF

# Old folders to delete once they are empty (never deleted while they still hold a dashboard)
RETIRE=("3. Infrastructure" "4. Cost" "Security Team" "Helpdesk" "Director" "CABI")
# ---------------------------------------------------------------- end of settings

refresh_folders() { FJSON=$(api "$G/api/folders?limit=1000"); }
fuid() { jq -r --arg t "$1" '[.[] | select(.title == $t)][0].uid // empty' <<<"$FJSON"; }
tid() { api "$G/api/teams/search?name=$(jq -rn --arg n "$1" '$n|@uri')" | jq -r --arg n "$1" '[.teams[] | select(.name == $n)][0].id // empty'; }
refresh_folders

echo "== Teams"
while IFS='|' read -r team members; do
  [ -z "$team" ] && continue
  id=$(tid "$team")
  if [ -z "$id" ]; then
    chg; echo "  CREATE  team $team"
    DO && { id=$(api -X POST "$G/api/teams" -d "$(jq -cn --arg n "$team" '{name: $n}')" | jq -r '.teamId // empty'); echo "          created (id $id)"; }
  else echo "  ok      team $team"; fi
  for m in $members; do
    u=$(api "$G/api/users/lookup?loginOrEmail=$(jq -rn --arg m "$m" '$m|@uri')" | jq -r '.id // empty')
    [ -n "$u" ] || { echo "          ! $m has not signed in yet - add later"; continue; }
    if [ -n "$id" ] && api "$G/api/teams/$id/members" | jq -e --argjson u "$u" 'any(.[]; .userId == $u)' >/dev/null; then continue; fi
    chg; echo "  ADD     $m -> $team"
    DO && [ -n "$id" ] && api -X POST "$G/api/teams/$id/members" -d "{\"userId\":$u}" | jq -r '"          " + .message'
  done
done <<<"$TEAMS"
PLATFORM=$(tid Platform); [ -n "$PLATFORM" ] || { echo "Team 'Platform' not found - stopping."; exit 1; }
declare -A READALL=()
for t in "${READ_ALL_TEAMS[@]}"; do id=$(tid "$t"); [ -n "$id" ] && READALL[$id]=$t || echo "  ! team $t missing (created on --apply) - its access is set on the next run"; done

echo "== Folders"
while IFS='|' read -r title nuid access; do
  [ -z "$title" ] && continue
  if [ -n "$(fuid "$title")" ]; then echo "  ok      $title"; continue; fi
  [ -n "$nuid" ] || { echo "  ! $title does not exist (Helm-provisioned folder?) - skipped"; continue; }
  chg; echo "  CREATE  $title"
  DO && api -X POST "$G/api/folders" -d "$(jq -cn --arg t "$title" --arg u "$nuid" '{uid: $u, title: $t}')" | jq -r '"          " + (.title // .message)'
done <<<"$FOLDERS"
refresh_folders

echo "== Dashboards"
DASH=$(api "$G/api/search?type=dash-db&limit=5000")
while IFS='|' read -r uid folder; do
  [ -z "$uid" ] && continue
  title=$(jq -r --arg u "$uid" '[.[] | select(.uid == $u)][0].title // empty' <<<"$DASH")
  [ -n "$title" ] || { echo "  ! dashboard $uid not found - skipped"; continue; }
  want=$(fuid "$folder")
  [ -n "$want" ] || { echo "  MOVE    $title -> $folder (after the folder is created)"; chg; continue; }
  have=$(jq -r --arg u "$uid" '[.[] | select(.uid == $u)][0].folderUid // ""' <<<"$DASH")
  if [ "$have" = "$want" ]; then echo "  ok      $title  ($folder)"; continue; fi
  chg; echo "  MOVE    $title  ->  $folder"
  if DO; then
    body=$(api "$G/api/dashboards/uid/$uid")
    if [ "$(jq -r '.meta.provisioned' <<<"$body")" = "true" ]; then echo "          ! provisioned - cannot be moved here"; continue; fi
    jq -c --arg f "$want" '{dashboard: .dashboard, folderUid: $f, overwrite: true, message: "moved by grafana-organise.sh"}' <<<"$body" \
      | api -X POST "$G/api/dashboards/db" -d @- | jq -r '"          " + (.status // .message)'
  fi
done <<<"$PLACE"

echo "== Folder access"
setp() { DO && api -X POST "$G/api/access-control/folders/$1/$2" -d "{\"permission\":\"$3\"}" | jq -r '"          " + .message'; }
while IFS='|' read -r title nuid access; do
  [ -z "$title" ] && continue
  fu=$(fuid "$title"); [ -n "$fu" ] || continue
  P=$(api "$G/api/access-control/folders/$fu")
  # wanted: Platform Edit + listed entries; nothing for Viewer/Editor roles unless "everyone"
  want_viewer=""; declare -A want_team=(["$PLATFORM"]=Edit); declare -A tname=(["$PLATFORM"]=Platform)
  IFS=',' read -ra entries <<<"$access"
  for e in "${entries[@]}"; do
    [ -z "$e" ] && continue
    who=${e%%=*}; p=${e#*=}
    case "$who" in
      everyone) want_viewer=$p ;;
      team:*) id=$(tid "${who#team:}"); [ -n "$id" ] && { want_team[$id]=$p; tname[$id]=${who#team:}; } || echo "  ! team ${who#team:} missing (created on --apply) - its access is set on the next run" ;;
    esac
  done
  for id in "${!READALL[@]}"; do [ -n "${want_team[$id]:-}" ] || { want_team[$id]=View; tname[$id]=${READALL[$id]}; }; done
  out=""
  cur_v=$(jq -r 'map(select(.builtInRole == "Viewer" and (.isInherited | not)))[0].permission // ""' <<<"$P")
  cur_e=$(jq -r 'map(select(.builtInRole == "Editor" and (.isInherited | not)))[0].permission // ""' <<<"$P")
  [ "$cur_v" != "$want_viewer" ] && { out+="  role Viewer: ${cur_v:-none} -> ${want_viewer:-none}"$'\n'; setp "$fu" builtInRoles/Viewer "$want_viewer" >/dev/null; }
  [ -n "$cur_e" ] && { out+="  role Editor: $cur_e -> none (Platform edits)"$'\n'; setp "$fu" builtInRoles/Editor "" >/dev/null; }
  for id in "${!want_team[@]}"; do
    cur=$(jq -r --argjson t "$id" 'map(select(.teamId == $t and (.isInherited | not)))[0].permission // ""' <<<"$P")
    [ "$cur" != "${want_team[$id]}" ] && { out+="  team ${tname[$id]}: ${cur:-none} -> ${want_team[$id]}"$'\n'; setp "$fu" "teams/$id" "${want_team[$id]}" >/dev/null; }
  done
  # other teams / users with direct access that are not in the list
  extra=$(jq -r --argjson keep "$(printf '%s\n' "${!want_team[@]}" | jq -sc 'map(tonumber)')" '
    .[] | select(.isInherited | not) | select((.teamId // 0) > 0 and ((.teamId) as $t | $keep | index($t) | not)) | "teams/\(.teamId)|team \(.team)"' <<<"$P")
  while IFS='|' read -r path name; do [ -z "$path" ] && continue; out+="  $name: removed"$'\n'; setp "$fu" "$path" "" >/dev/null; done <<<"$extra"
  unset want_team tname
  if [ -z "$out" ]; then echo "  ok      $title"; else chg; echo "  CHANGE  $title"; printf '%s' "$out" | sed 's/^/        /'; fi
done <<<"$FOLDERS"

echo "== Folders not listed above (read-all teams only; nothing else changed)"
LISTED=$(while IFS='|' read -r title nuid access; do [ -n "$title" ] && fuid "$title"; done <<<"$FOLDERS" | jq -R . | jq -sc 'map(select(. != ""))')
refresh_folders
while IFS=$'\t' read -r fu title; do
  [ -z "$fu" ] && continue
  P=$(api "$G/api/access-control/folders/$fu"); out=""
  for id in "${!READALL[@]}"; do
    cur=$(jq -r --argjson t "$id" 'map(select(.teamId == $t))[0].permission // ""' <<<"$P")
    [ -n "$cur" ] || { out+="  team ${READALL[$id]}: none -> View"$'\n'; setp "$fu" "teams/$id" View >/dev/null; }
  done
  if [ -z "$out" ]; then echo "  ok      $title"; else chg; echo "  CHANGE  $title"; printf '%s' "$out" | sed 's/^/        /'; fi
done < <(jq -r --argjson l "$LISTED" '.[] | select(.uid as $u | $l | index($u) | not) | "\(.uid)\t\(.title)"' <<<"$FJSON")

echo "== Dashboards with their own wider access (removed in folders that are not open to everyone)"
OPEN=$(while IFS='|' read -r title nuid access; do [[ "$access" == *everyone=* ]] && fuid "$title"; done <<<"$FOLDERS" | jq -R . | jq -sc 'map(select(. != ""))')
api "$G/api/search?type=dash-db&limit=5000" | jq -r --argjson o "$OPEN" '.[] | select((.folderUid // "") as $f | $o | index($f) | not) | "\(.uid)\t\(.title)"' |
while IFS=$'\t' read -r u t; do
  P=$(api "$G/api/access-control/dashboards/$u")
  for r in Viewer Editor; do
    if jq -e --arg r "$r" 'any(.[]; .builtInRole == $r and (.isInherited | not))' <<<"$P" >/dev/null; then
      echo "  CLOSE   $t  (has its own $r access)"
      DO && api -X POST "$G/api/access-control/dashboards/$u/builtInRoles/$r" -d '{"permission":""}' | jq -r '"          " + .message'
    fi
  done
done

echo "== Dashboards outside any folder (General) - read-all teams get View on each"
api "$G/api/search?type=dash-db&limit=5000" | jq -r '.[] | select((.folderUid // "") == "") | "\(.uid)\t\(.title)"' |
while IFS=$'\t' read -r u t; do
  [ -z "$u" ] && continue
  P=$(api "$G/api/access-control/dashboards/$u")
  for id in "${!READALL[@]}"; do
    if ! jq -e --argjson i "$id" 'any(.[]; .teamId == $i)' <<<"$P" >/dev/null; then
      echo "  ADD     ${READALL[$id]} View -> $t"
      DO && api -X POST "$G/api/access-control/dashboards/$u/teams/$id" -d '{"permission":"View"}' | jq -r '"          " + .message'
    fi
  done
done

echo "== Old folders"
refresh_folders
COUNTS=$(api "$G/api/search?type=dash-db&limit=5000" | jq -c 'group_by(.folderUid // "") | map({key: (.[0].folderUid // ""), value: length}) | from_entries')
for f in "${RETIRE[@]}"; do
  u=$(fuid "$f"); [ -n "$u" ] || continue
  n=$(jq -r --arg u "$u" '.[$u] // 0' <<<"$COUNTS")
  if [ "$n" -gt 0 ]; then echo "  keep    $f  (still holds $n dashboard(s) - deleted on a later run once empty)"; continue; fi
  chg; echo "  DELETE  $f  (empty)"
  DO && api -X DELETE "$G/api/folders/$u" | jq -r '"          " + (.message // "deleted")'
done

echo
if DO; then echo "Done. Run it again without --apply: everything should say ok (teams created now get their folder access on that run)."
elif [ "$CHANGES" -gt 0 ]; then echo "$CHANGES change(s) needed. Nothing was changed. Run again with --apply to make them."
else echo "Everything is already in place."; fi

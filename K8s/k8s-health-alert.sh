#!/bin/bash
# k8s-health-alert.sh - run the health report often, but only EMAIL when something changes.
#
#   k8s-health-alert.sh            hourly run: email only if issues are NEW or RESOLVED,
#                                  or a CRITICAL issue is still open (reminder every REMIND_HOURS)
#   k8s-health-alert.sh --digest   daily run: always email the full report (proves monitoring is alive)
#   k8s-health-alert.sh --test     show what it would do; send nothing, change nothing
#   k8s-health-alert.sh --init     record today's issues as the baseline without emailing
#
# Uses k8s-health-summary.sh --dry-run for the checks (that script is not modified), and the
# RECIPIENTS list from it. Long-standing issues (K8s version, old certificates, node-02 disk)
# only appear in the daily digest until they change.
#
# Cron (user its, master-01; times are UTC):
#   5 * * * *  /home/its/scripts/k8s-health-alert.sh          >> /home/its/k8s-health/alert.log 2>&1
#   45 6 * * * /home/its/scripts/k8s-health-alert.sh --digest >> /home/its/k8s-health/alert.log 2>&1
set -u
SCRIPT="${K8S_HEALTH_SCRIPT:-$HOME/scripts/k8s-health-summary.sh}"
STATE="${K8S_ALERT_STATE:-$HOME/k8s-health/alert-state}"
SENDMAIL="${SENDMAIL:-/usr/sbin/sendmail}"
REMIND_HOURS=4          # repeat interval while a critical issue stays open
RESOLVE_AFTER=2         # an issue must be gone for this many runs before "resolved" (stops flapping)
# Components whose problems count as CRITICAL (reminders while open). Others are warnings.
CRITICAL_COMPONENTS='Nodes|etcd|etcd Backup|Longhorn|RabbitMQ \(development\)|RabbitMQ \(staging\)|Deployments|StatefulSets|DaemonSets|Ingress|Build Agents'

MODE=hourly
case "${1:-}" in
  --digest) MODE="digest" ;; --test) MODE="test" ;; --init) MODE="init" ;; "") ;;
  -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
  *) echo "unknown option $1"; exit 2 ;;
esac

mkdir -p "$STATE"
exec 9>"$STATE/lock"; flock -n 9 || { echo "$(date -u '+%F %T') another run is in progress"; exit 0; }
eval "$(grep -m1 '^RECIPIENTS=' "$SCRIPT")"          # same recipients as the health report
log() { echo "$(date -u '+%F %T') [$MODE] $*"; }

# ---- 1. run the checks (no email) --------------------------------------------------------
OUT=$("$SCRIPT" --dry-run 2>&1); RC=$?
SUBJECT=$(grep -m1 '^Subject:' <<<"$OUT" | sed 's/^Subject: *//')
HTML=$(grep -m1 -o 'HTML version saved to [^)]*' <<<"$OUT" | sed 's/HTML version saved to //')
[ -n "$SUBJECT" ] || SUBJECT="Kubernetes Health - CHECK FAILED"

# ---- 2. turn the report into a list of issues ("fingerprint") ----------------------------
# Only names + states, never counters or percentages, so a number changing is not "new".
fingerprint() {
  awk -v rc="$RC" '
    function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
    function workload(p,   n, a, last, prev) {   # strip ReplicaSet hash / random pod suffix (no regex intervals: mawk-safe)
      n = split(p, a, "-"); if (n < 2) return p
      last = a[n]; prev = a[n-1]
      if (length(last) == 5 && last ~ /^[a-z0-9]+$/) {
        if (n >= 3 && length(prev) >= 6 && length(prev) <= 10 && prev ~ /^[a-z0-9]+$/ && prev ~ /[0-9]/) return substr(p, 1, length(p) - length(last) - length(prev) - 2)
        if (last ~ /[0-9]/) return substr(p, 1, length(p) - length(last) - 1)
      }
      return p }
    /^-+$/ { next }
    /^[A-Z][A-Za-z &\/()0-9_-]+$/ && !/  / { sec = $0; next }        # section headings
    sec == "Platform Health" || sec == "Critical Services" {
      if (match($0, /  +(HEALTHY|DEGRADED|FAILED|UNKNOWN|WARNING|CRITICAL|DISABLED)( |$)/)) {
        name = trim(substr($0, 1, RSTART - 1)); st = trim(substr($0, RSTART, RLENGTH))
        if (st == "HEALTHY" || st == "DISABLED") next
        detail = substr($0, RSTART + RLENGTH); nodes = ""
        while (match(detail, /kubernetes-[a-z]+-[0-9]+/)) { nodes = nodes " " substr(detail, RSTART, RLENGTH); detail = substr(detail, RSTART + RLENGTH) }
        print "COMP|" name "|" st (nodes != "" ? "|" trim(nodes) : "")
      }
      next }
    sec == "Nodes" && $1 ~ /^kubernetes-/ && $2 != "Ready" { print "NODE|" $1 "|" $2; print "RAW\tNODE|" $1 "|" $2 "\t\t" $1; next }
    sec == "Active Pod Issues" && NF >= 4 && $1 ~ /^[a-z0-9-]+$/ && $1 != "None" { print "POD|" $1 "/" workload($2) "|" $3; print "RAW\tPOD|" $1 "/" workload($2) "|" $3 "\t" $1 "\t" $2; next }
    sec == "Longhorn Volume Issues" && $1 ~ /^pvc-/ && $3 == "faulted" { print "VOL|" $1 "|faulted|" $4; next }
    sec == "Certificates Needing Attention" && NF >= 2 && $1 ~ /\// { print "CERT|" $1 "|" $2; next }
    END { if (rc >= 2) print "CHECK|health check failed|exit " rc }   # 1 = ATTENTION REQUIRED (normal), 2+ = check failed
  ' <<<"$OUT" | sort -u
}
FP=$(fingerprint)
RAW=$(grep $'^RAW\t' <<<"$FP" | cut -f2-)          # "<issue>\t<namespace>\t<pod or node>" for diagnostics
CUR=$(grep -v $'^RAW\t' <<<"$FP")
# Storage checks added 12 Nov 2026: read-only RWX shares, RabbitMQ disk not writable.
STORAGE_SCRIPT="${STORAGE_SCRIPT:-$HOME/scripts/storage-health.sh}"
if [ -x "$STORAGE_SCRIPT" ]; then
  CUR=$(printf '%s\n%s' "$CUR" "$("$STORAGE_SCRIPT" --items 2>/dev/null)" | sed '/^$/d' | sort -u)
fi
if [ "$RC" -lt 2 ] && ! grep -q '^STATUS' <<<"$OUT"; then
  CUR=$(printf '%s\n%s' "$CUR" "CHECK|health check produced no report|exit 0" | sed '/^$/d' | sort -u)
fi
if grep -q '^CHECK|' <<<"$CUR"; then
  # The check itself failed: we can't see the cluster, so carry the previous issues forward
  # rather than wrongly reporting them all as resolved.
  touch "$STATE/active"
  CUR=$( { grep '^CHECK|' <<<"$CUR"; grep -v '^CHECK|' "$STATE/active"; } | sort -u)
fi

# ---- 3. compare with last run (with flap protection for resolutions) ---------------------
touch "$STATE/active" "$STATE/missing"
NEW=$(comm -13 "$STATE/active" <(echo "$CUR" | sed '/^$/d'))
RESOLVED=""; KEEP=""; MISSING_NEXT=""
while IFS= read -r item; do
  [ -n "$item" ] || continue
  if grep -qxF "$item" <<<"$CUR"; then continue; fi
  n=$(awk -F'\t' -v i="$item" '$1==i{print $2}' "$STATE/missing"); n=$(( ${n:-0} + 1 ))
  if [ "$n" -ge "$RESOLVE_AFTER" ]; then RESOLVED+="$item"$'\n'
  else KEEP+="$item"$'\n'; MISSING_NEXT+="$item"$'\t'"$n"$'\n'; fi
done < "$STATE/active"
ACTIVE_NEXT=$(printf '%s\n%s' "$CUR" "$KEEP" | sed '/^$/d' | sort -u)
CRITICAL=$(grep -E "^(NODE|VOL|CHECK)\||^COMP\|($CRITICAL_COMPONENTS)\|" <<<"$CUR" || true)
RESOLVED=$(sed '/^$/d' <<<"$RESOLVED")

now=$(date +%s); last_alert=$(cat "$STATE/last-alert" 2>/dev/null || echo 0)
REASON=""
case "$MODE" in
  digest) REASON="daily digest" ;;
  init)   REASON="" ;;
  *)
    if [ -n "$NEW" ] || [ -n "$RESOLVED" ]; then REASON="change"
    elif [ -n "$CRITICAL" ] && [ $((now - last_alert)) -ge $((REMIND_HOURS * 3600)) ]; then REASON="reminder"
    fi ;;
esac

# ---- 3b. collect details for NEW pod / node issues (kept in ~/k8s-health/incidents) -------
DETAIL_DIR="$(dirname "$STATE")/incidents"
KC="timeout 20 kubectl"
pod_details() {  # ns pod
  local ns=$1 pod=$2
  echo "===== Pod $ns/$pod  (collected $(date -u '+%F %T') UTC)"
  $KC -n "$ns" get pod "$pod" -o json 2>/dev/null | jq -r '
    "Owner: \(.metadata.ownerReferences[0].kind // "-")/\(.metadata.ownerReferences[0].name // "-")   Node: \(.spec.nodeName // "-")   Phase: \(.status.phase // "-")   Started: \(.status.startTime // "-")",
    (.spec.containers[] | "Image: \(.name) = \(.image)"),
    (((.status.initContainerStatuses // []) + (.status.containerStatuses // []))[] |
      "Container \(.name): ready=\(.ready) restarts=\(.restartCount)"
      + (if .state.waiting then "  NOW: \(.state.waiting.reason) \((.state.waiting.message // "")[0:200])" else "" end)
      + (if .lastState.terminated then "  LAST EXIT: code \(.lastState.terminated.exitCode) \(.lastState.terminated.reason // "") at \(.lastState.terminated.finishedAt // "-") \((.lastState.terminated.message // "")[0:300])" else "" end))
  ' 2>/dev/null || echo "(pod no longer exists)"
  echo "--- Events"
  $KC -n "$ns" get events --field-selector "involvedObject.name=$pod" --sort-by=.lastTimestamp \
     -o custom-columns='TIME:.lastTimestamp,TYPE:.type,REASON:.reason,MESSAGE:.message' 2>/dev/null | tail -12 | cut -c1-300
  echo "--- Logs from the last crash (previous container, last 40 lines)"
  $KC -n "$ns" logs "$pod" --all-containers --previous --tail=40 2>&1 | tail -40 | cut -c1-300
  echo "--- Current logs (last 15 lines)"
  $KC -n "$ns" logs "$pod" --all-containers --tail=15 2>&1 | tail -15 | cut -c1-300
}
node_details() {  # node
  local node=$1
  echo "===== Node $node  (collected $(date -u '+%F %T') UTC)"
  $KC describe node "$node" 2>/dev/null | sed -n '/^Conditions:/,/^Addresses:/p' | head -12 | cut -c1-200
  echo "--- Events"
  $KC get events -A --field-selector "involvedObject.name=$node" --sort-by=.lastTimestamp \
     -o custom-columns='TIME:.lastTimestamp,TYPE:.type,REASON:.reason,MESSAGE:.message' 2>/dev/null | tail -10 | cut -c1-300
  echo "--- Pods on the node not Running/Succeeded"
  $KC get pods -A --field-selector "spec.nodeName=$node,status.phase!=Running,status.phase!=Succeeded" 2>/dev/null | head -15
}
DETAILS=""; DETAIL_FILES=""
if [ -n "$NEW" ] && { [ "$MODE" = hourly ] || [ "$MODE" = test ]; }; then
  mkdir -p "$DETAIL_DIR"; find "$DETAIL_DIR" -type f -mtime +30 -delete 2>/dev/null
  done_items=0
  while IFS=$'\t' read -r issue ns obj; do
    grep -qxF "$issue" <<<"$NEW" || continue
    [ "$done_items" -lt 5 ] || break                      # cap: details for at most 5 objects per run
    if [ -n "$ns" ]; then d=$(pod_details "$ns" "$obj"); f="$DETAIL_DIR/$(date -u +%Y%m%d-%H%M)-$ns-$obj.txt"
    else d=$(node_details "$obj"); f="$DETAIL_DIR/$(date -u +%Y%m%d-%H%M)-$obj.txt"; fi
    [ "$MODE" = test ] || { printf '%s\n' "$d" > "$f"; DETAIL_FILES+="$f"$'\n'; }
    DETAILS+="$d"$'\n\n'; done_items=$((done_items + 1))
  done <<<"$RAW"
fi

count() { sed '/^$/d' <<<"$1" | wc -l; }
log "rc=$RC issues=$(count "$CUR") new=$(count "$NEW") resolved=$(count "$RESOLVED") critical=$(count "$CRITICAL") -> ${REASON:-no email}"

if [ "$MODE" = test ]; then
  echo "--- current issues";  echo "${CUR:-(none)}"
  echo "--- new";             echo "${NEW:-(none)}"
  echo "--- resolved";        echo "${RESOLVED:-(none)}"
  echo "--- critical";        echo "${CRITICAL:-(none)}"
  echo "--- would email: ${REASON:-no}"
  [ -z "$DETAILS" ] || { echo "--- details that would be included"; printf '%s' "$DETAILS"; }
  exit 0
fi

# ---- 4. send ------------------------------------------------------------------------------
pretty() { sed '/^$/d; s/^COMP|/Component: /; s/^NODE|/Node: /; s/^POD|/Pod: /; s/^VOL|/Volume: /; s/^CERT|/Certificate: /; s/^CHECK|/Check: /; s/|/ - /g' <<<"$1"; }
esc() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }
section() {  # title colour items
  [ -n "$3" ] || return 0
  printf '<p style="margin:6px 0 2px;font-weight:bold;color:%s">%s</p><ul style="margin:0 0 6px 18px;padding:0">' "$2" "$1"
  pretty "$3" | esc | sed 's#.*#<li>&</li>#'; printf '</ul>'
}
if [ -n "$REASON" ]; then
  case "$REASON" in
    change)   PREFIX="[k8s] $(count "$NEW") new, $(count "$RESOLVED") resolved" ;;
    reminder) PREFIX="[k8s] REMINDER: $(count "$CRITICAL") critical issue(s) still open" ;;
    *)        PREFIX="[k8s daily]" ;;
  esac
  BANNER=$( {
    printf '<div style="font-family:Segoe UI,Arial,sans-serif;font-size:14px;border:1px solid #ccc;border-radius:6px;padding:10px 14px;margin:10px 0;background:#fafafa">'
    printf '<div style="font-weight:bold;margin-bottom:4px">%s</div>' "$(echo "$PREFIX" | esc)"
    section "New since last check" "#b42318" "$NEW"
    section "Resolved" "#067647" "$RESOLVED"
    [ "$REASON" = change ] || [ "$REASON" = reminder ] && section "Critical issues open now" "#b42318" "$CRITICAL"
    [ "$REASON" = "daily digest" ] && section "All open issues" "#344054" "$CUR"
    if [ -n "$DETAILS" ]; then
      printf '<p style="margin:10px 0 2px;font-weight:bold">Details for the new issues</p>'
      printf '<pre style="font-family:Consolas,monospace;font-size:12px;background:#f2f4f7;border:1px solid #ddd;padding:8px;white-space:pre-wrap">%s</pre>' "$(printf '%s' "$DETAILS" | esc)"
      printf '<div style="color:#667085;font-size:12px">Saved on kubernetes-master-01: %s</div>' "$(printf '%s' "$DETAIL_FILES" | sed '/^$/d' | tr '\n' ' ' | esc)"
    fi
    printf '<div style="color:#667085;font-size:12px;margin-top:6px">Hourly checks email only on changes; critical issues repeat every %sh; full report daily. Full report below.</div></div>' "$REMIND_HOURS"
  } )
  if [ -n "$HTML" ] && [ -f "$HTML" ]; then
    BODY=$(awk -v b="$BANNER" 'done==0 && /<body[^>]*>/ { sub(/<body[^>]*>/, "&" b); done=1 } { print } END { if (!done) print b }' "$HTML")
  else
    BODY="$BANNER<pre>$(esc <<<"$OUT")</pre>"
  fi
  TO=$(printf '%s, ' "${RECIPIENTS[@]}"); TO=${TO%, }
  if { printf 'To: %s\nSubject: %s - %s\nMIME-Version: 1.0\nContent-Type: text/html; charset=UTF-8\n\n' "$TO" "$PREFIX" "$SUBJECT"
       printf '%s\n' "$BODY"; } | "$SENDMAIL" -t; then
    log "emailed: $PREFIX"
    [ "$REASON" = "daily digest" ] || echo "$now" > "$STATE/last-alert"
  else
    log "SENDMAIL FAILED - state not updated, will retry next run"; exit 1
  fi
fi

# ---- 5. save state ------------------------------------------------------------------------
printf '%s\n' "$ACTIVE_NEXT" | sed '/^$/d' > "$STATE/active"
printf '%s' "$MISSING_NEXT" > "$STATE/missing"
[ "$MODE" = init ] && log "baseline recorded: $(count "$CUR") issue(s)"
exit 0

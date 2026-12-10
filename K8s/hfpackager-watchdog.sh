#!/usr/bin/env bash
# Stop-gap for gaia-hfpackager: after a RabbitMQ broker restart (e.g. the weekly AKS node image upgrade) a pod can lose its
# consumer and spin in a "Waiting for messages..." loop - one full CPU core and millions of log lines, which pushes the
# Log Analytics workspace over its daily cap. This finds such a pod and deletes it; the Deployment starts a fresh one.
# Only ever touches pods named gaia-hfpackager-* in namespace production. Remove once the app reconnects properly.
#   ~/scripts/hfpackager-watchdog.sh              check and fix
#   ~/scripts/hfpackager-watchdog.sh --dry-run    check only, change nothing
# A pod is restarted only if it is busy (>= LIMIT_M millicores) AND flooding the log, on two runs in a row.
# Cron on kubernetes-master-01 (every 10 minutes):
#   */10 * * * * /home/its/scripts/hfpackager-watchdog.sh >> /home/its/aks-health/hfpackager-watchdog.log 2>&1
set -uo pipefail
MODE=${1:-}
NS=production; APP=gaia-hfpackager
LIMIT_M=${LIMIT_M:-800}          # CPU (millicores) that counts as busy; the loop sits at ~990m, normal is under 20m
LINES_2M=${LINES_2M:-500}        # "Waiting for messages" lines in 2 minutes that count as a flood
K() { kubectl --kubeconfig "${AKS_KUBECONFIG:-$HOME/.kube/aks-production.config}" --request-timeout=40s "$@"; }
STATE=$HOME/aks-health/hfpackager-watchdog.state
mkdir -p "$(dirname "$STATE")"; touch "$STATE"
now=$(date -u +%FT%TZ)

top=$(K top pods -n "$NS" --no-headers 2>/dev/null) || { echo "$now WARNING: kubectl top failed - nothing checked"; exit 1; }
busy=$(awk -v a="$APP-" -v t="$LIMIT_M" 'index($1, a) == 1 {
          c = $2; if (c ~ /m$/) { sub(/m$/, "", c); c += 0 } else { c = c * 1000 }
          if (c >= t) print $1, c "m" }' <<<"$top")

if [[ -z $busy ]]; then : > "$STATE"; exit 0; fi       # all quiet - forget earlier suspects

flagged=""
while read -r pod cpu; do
    n=$(K logs -n "$NS" "$pod" --since=2m 2>/dev/null | grep -c 'Waiting for messages')
    if (( n < LINES_2M )); then
        echo "$now $pod busy ($cpu) but only $n 'Waiting for messages' lines in 2 min - real work, left alone"; continue
    fi
    if grep -qx "$pod" "$STATE"; then
        echo "$now $pod stuck in its RabbitMQ loop ($cpu, $n lines/2 min) on two runs - deleting it${MODE:+ (dry run)}"
        [[ $MODE == --dry-run ]] || K delete pod -n "$NS" "$pod" --wait=false
    else
        echo "$now $pod looks stuck ($cpu, $n lines/2 min) - restarting it next run if still stuck"
        flagged+="$pod"$'\n'
    fi
done <<<"$busy"
printf '%s' "$flagged" > "$STATE"                        # only pods seen stuck on this run carry over

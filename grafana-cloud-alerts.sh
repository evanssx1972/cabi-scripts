#!/usr/bin/env bash
# Grafana Cloud outage alerting as code: folder CABI, email contact point, and the alert
# "CABI on-prem monitoring stopped reporting" (fires when on-prem Prometheus stops sending data).
# Safe to re-run: creates what is missing, updates what exists. Rules stay editable in the UI.
#   GC_URL=https://serenestingray2452.grafana.net  ./grafana-cloud-alerts.sh        (asks for a service account token)
set -uo pipefail
GC_URL=${GC_URL:-https://serenestingray2452.grafana.net}
DS_NAME=${DS_NAME:-grafanacloud-serenestingray2452-prom}
EMAILS=${EMAILS:-"s.evans@cabi.org;s.steele@cabi.org;m.sharma@cabi.org"}
CP_NAME="CABI infrastructure"; FOLDER_UID=cabi; GROUP=outage; RULE_UID=cabi-onprem-stopped
[ -n "${GC_TOKEN:-}" ] || { read -rs -p "Grafana Cloud service account token: " GC_TOKEN; echo; }
B=$(mktemp); trap 'rm -f "$B"' EXIT; CODE=000
api() {  # api METHOD PATH [JSON] -> HTTP code in $CODE, response body in file $B (runs in this shell, not a subshell)
  local m=$1 p=$2 d=${3:-}
  CODE=$(curl -s -o "$B" -w '%{http_code}' -X "$m" "$GC_URL$p" -H @<(printf 'Authorization: Bearer %s\n' "$GC_TOKEN") \
         -H 'Content-Type: application/json' -H 'X-Disable-Provenance: true' ${d:+--data "$d"}); }
ok() { case "$CODE" in 2*) echo "  OK ($CODE)";; *) echo "  FAILED ($CODE): $(head -c 300 "$B")"; return 1;; esac; }

echo "== data source $DS_NAME"
api GET "/api/datasources/name/$DS_NAME"; DS_UID=$(jq -r '.uid // empty' "$B" 2>/dev/null)
[ -n "$DS_UID" ] || { echo "  not found (HTTP $CODE) - check DS_NAME and that the token has the Admin role"; exit 1; }
echo "  uid $DS_UID"

echo "== folder CABI"
api GET "/api/folders/$FOLDER_UID"
if [ "$CODE" = 200 ]; then echo "  exists"; else api POST /api/folders "$(jq -cn --arg u "$FOLDER_UID" '{uid:$u,title:"CABI"}')"; ok; fi

echo "== contact point $CP_NAME -> $EMAILS"
CP=$(jq -cn --arg n "$CP_NAME" --arg a "$EMAILS" '{name:$n,type:"email",settings:{addresses:$a,singleEmail:true}}')
api GET "/api/v1/provisioning/contact-points?name=$(jq -rn --arg n "$CP_NAME" '$n|@uri')"; CP_UID=$(jq -r '.[0].uid // empty' "$B" 2>/dev/null)
if [ -n "$CP_UID" ]; then api PUT "/api/v1/provisioning/contact-points/$CP_UID" "$(jq -c --arg u "$CP_UID" '. + {uid:$u}' <<<"$CP")"; ok
else api POST /api/v1/provisioning/contact-points "$CP"; ok; fi

echo "== alert rule: CABI on-prem monitoring stopped reporting"
RULE=$(jq -cn --arg ds "$DS_UID" --arg f "$FOLDER_UID" --arg g "$GROUP" --arg u "$RULE_UID" --arg cp "$CP_NAME" '{
  uid: $u, title: "CABI on-prem monitoring stopped reporting", folderUID: $f, ruleGroup: $g, condition: "C",
  data: [
    {refId:"A", relativeTimeRange:{from:900,to:0}, datasourceUid:$ds,
     model:{refId:"A", expr:"absent_over_time(up{job=\"apiserver\"}[10m])", instant:true, range:false}},
    {refId:"B", datasourceUid:"__expr__", model:{refId:"B", type:"reduce", expression:"A", reducer:"last"}},
    {refId:"C", datasourceUid:"__expr__", model:{refId:"C", type:"threshold", expression:"B",
      conditions:[{evaluator:{type:"gt", params:[0]}}]}}],
  noDataState: "OK", execErrState: "Error", for: "5m",
  labels: {severity:"critical", site:"cabi-hq"},
  annotations: {
    summary: "On-prem Prometheus has stopped sending data to Grafana Cloud",
    description: "No data from the on-prem Kubernetes cluster for 10+ minutes. Possible causes: cluster or Prometheus down, VMware/HQ outage, or the HQ internet link. On-prem alert emails will not be arriving either. Last known state: Explore in Grafana Cloud. Runbook: https://claude.ai/artifact/CDstj72Qhyew2cRnBStPYJ"},
  notification_settings: {receiver: $cp, group_wait: "30s", group_interval: "5m", repeat_interval: "4h"} }')
api GET "/api/v1/provisioning/alert-rules/$RULE_UID"
if [ "$CODE" = 200 ]; then api PUT "/api/v1/provisioning/alert-rules/$RULE_UID" "$RULE"; else api POST /api/v1/provisioning/alert-rules "$RULE"; fi
ok || head -c 400 "$B"; echo

echo "== evaluate every 1 minute"
api GET "/api/v1/provisioning/folder/$FOLDER_UID/rule-groups/$GROUP"; G=$(jq -c '.interval = 60' "$B")
api PUT "/api/v1/provisioning/folder/$FOLDER_UID/rule-groups/$GROUP" "$G"; ok || head -c 400 "$B"; echo

echo "Done. Check: $GC_URL/alerting/list  (rule should show Normal). Test the email: Alerting > Contact points > $CP_NAME > Test."

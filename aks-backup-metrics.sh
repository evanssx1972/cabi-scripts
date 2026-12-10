#!/usr/bin/env bash
# Azure Backup for AKS (Backup vaults) -> Pushgateway (job="aks-backup") for the Backups dashboard.
# Read-only: lists vaults, backup instances and backup jobs with the az CLI login already used by the other AKS scripts.
#   ~/scripts/aks-backup-metrics.sh --dry-run     print metrics, push nothing
#   ~/scripts/aks-backup-metrics.sh --discover    show the raw vault / instance / job fields (for troubleshooting)
# Cron (hourly): 17 * * * * /home/its/scripts/aks-backup-metrics.sh >> /home/its/aks-health/aks-backup.log 2>&1
# Optional: AKS_BACKUP_SUBSCRIPTIONS="sub1 sub2" to look beyond the current az subscription.
set -uo pipefail
umask 077
MODE=${1:-}
PG="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}'):9091}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
warn() { echo "$(date -u +%FT%T) WARNING: $*" >&2; }
az extension show -n dataprotection >/dev/null 2>&1 || az extension add -n dataprotection --only-show-errors >/dev/null 2>&1

SUBS=${AKS_BACKUP_SUBSCRIPTIONS:-$(az account show --query id -o tsv 2>/dev/null)}
OK=1; : > "$T/inst.json"; : > "$T/jobs.json"; : > "$T/vaults.json"
for S in $SUBS; do
  if ! az dataprotection backup-vault list --subscription "$S" -o json > "$T/v.json" 2>"$T/err"; then
    warn "vault list failed for subscription $S: $(head -c 200 "$T/err")"; OK=0; continue; fi
  jq -c --arg s "$S" '.[] | {name, rg: (.id | split("/")[4]), sub: $s}' "$T/v.json" >> "$T/vaults.json"
done
while read -r V; do
  name=$(jq -r .name <<<"$V"); rg=$(jq -r .rg <<<"$V"); sub=$(jq -r .sub <<<"$V")
  az dataprotection backup-instance list --vault-name "$name" -g "$rg" --subscription "$sub" -o json 2>>"$T/err" \
    | jq -c --arg v "$name" '.[] | {vault: $v, instance: (.properties.friendlyName // .name), datasource: (.properties.dataSourceInfo.resourceName // ""),
        ds_type: (.properties.dataSourceInfo.datasourceType // .properties.dataSourceInfo.resourceType // ""),
        status: (.properties.protectionStatus.status // "Unknown"), state: (.properties.currentProtectionState // ""),
        error: (.properties.protectionStatus.errorDetails.message // "")}' >> "$T/inst.json" || { warn "instance list failed for $name"; OK=0; }
  az dataprotection job list --vault-name "$name" -g "$rg" --subscription "$sub" -o json 2>>"$T/err" \
    | jq -c --arg v "$name" '.[] | .properties | {vault: $v, instance: (.backupInstanceFriendlyName // ""), datasource: (.dataSourceName // ""),
        category: (.operationCategory // ""), operation: (.operation // ""), status: (.status // ""), start: (.startTime // ""), end: (.endTime // ""),
        msg: ((.errorDetails // [])[0].message // (.errorDetails // [])[0].errorMessage // "")}' >> "$T/jobs.json" || { warn "job list failed for $name"; OK=0; }
done < "$T/vaults.json"

if [ "$MODE" = "--discover" ]; then
  echo "== vaults"; cat "$T/vaults.json"; echo "== backup instances"; cat "$T/inst.json"
  echo "== latest 5 jobs"; jq -s 'sort_by(.start) | reverse | .[0:5]' "$T/jobs.json"; [ -s "$T/err" ] && { echo "== errors"; head -c 800 "$T/err"; }; exit 0
fi

JQLIB='def esc: tostring | gsub("[\r\n\t]";" ") | gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
def ts: if . == null or . == "" then 0 else (sub("\\.[0-9]+";"") | sub("(Z|\\+00:00)$";"") | strptime("%Y-%m-%dT%H:%M:%S") | mktime) end;
def res: if . == "Completed" then 0 elif . == "CompletedWithWarnings" then 1 elif . == "Failed" then 2 elif . == "InProgress" then 3 else -1 end;'
{
  jq -r "$JQLIB"'"vault=\"\(.name|esc)\",rg=\"\(.rg|esc)\"" as $l | "aks_backup_vault_info{\($l)} 1"' "$T/vaults.json"
  jq -r "$JQLIB"'"vault=\"\(.vault|esc)\",instance=\"\(.instance|esc)\",datasource=\"\(.datasource|esc)\",ds_type=\"\(.ds_type|esc)\"" as $l |
     "aks_backup_instance_protected{\($l)} \(if .status == "ProtectionConfigured" then 1 else 0 end)",
     "aks_backup_instance_status{\($l),status=\"\(.status|esc)\",state=\"\(.state|esc)\",error=\"\(.error | .[0:200] | esc)\"} 1"' "$T/inst.json"
  jq -rs "$JQLIB"'map(select(.category == "Backup")) | group_by([.vault, .instance])[] | sort_by(.start | ts) | reverse as $j |
     ([$j[] | select((.status | res) >= 0 and (.status | res) <= 2)][0]) as $done |
     ([$j[] | select(.status == "Completed" or .status == "CompletedWithWarnings")][0]) as $good |
     "vault=\"\($j[0].vault|esc)\",instance=\"\($j[0].instance|esc)\",datasource=\"\($j[0].datasource|esc)\"" as $l |
     (if $done then "aks_backup_last_job_result{\($l)} \($done.status | res)", "aks_backup_last_job_end_timestamp{\($l)} \($done.end | ts)",
                   "aks_backup_last_job_duration_seconds{\($l)} \(($done.end | ts) - ($done.start | ts))" else empty end),
     (if $done and $done.status == "Failed" then "aks_backup_last_failure{\($l),message=\"\($done.msg | .[0:200] | esc)\"} 1" else empty end),
     (if $good then "aks_backup_last_success_timestamp{\($l)} \($good.end // $good.start | ts)" else empty end),
     "aks_backup_job_running{\($l)} \(if $j[0].status == "InProgress" then 1 else 0 end)"' "$T/jobs.json"
  jq -rs "$JQLIB"'(now - 86400) as $since | map(select(.category == "Backup" and (.start | ts) > $since)) as $r |
     "aks_backup_jobs_24h{result=\"success\"} \([$r[] | select(.status == "Completed")] | length)",
     "aks_backup_jobs_24h{result=\"warning\"} \([$r[] | select(.status == "CompletedWithWarnings")] | length)",
     "aks_backup_jobs_24h{result=\"failed\"} \([$r[] | select(.status == "Failed")] | length)"' "$T/jobs.json"
} > "$T/m" 2>>"$T/err" || { warn "could not build metrics: $(tail -c 200 "$T/err")"; OK=0; }
[ -s "$T/vaults.json" ] || { warn "no Backup vaults found in: $SUBS"; }

[ "$OK" = 1 ] || : > "$T/m"
echo "aks_backup_up $OK" >> "$T/m"
echo "aks_backup_collector_last_run_timestamp $(date +%s)" >> "$T/m"
LC_ALL=C sort -u -o "$T/m" "$T/m"
if [ "$MODE" = "--dry-run" ]; then cat "$T/m"; [ -s "$T/err" ] && { echo "== errors"; head -c 600 "$T/err"; }; exit 0; fi
METHOD=$([ "$OK" = 1 ] && echo PUT || echo POST)
curl -sf --max-time 20 -X "$METHOD" --data-binary @"$T/m" "$PG/metrics/job/aks-backup" >/dev/null || warn "push to Pushgateway failed"

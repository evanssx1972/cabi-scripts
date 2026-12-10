#!/usr/bin/env bash
# Reads backup status from Veeam Backup Enterprise Manager (HQ-VEEAM-EM01, REST API on 9398, read-only account
# cabi_uk\svc-grafana) and pushes it to the Pushgateway as job="veeam". Nothing is changed in Veeam.
# Credentials file (veeam.env):
#   VEEAM_EM_URL=https://HQ-VEEAM-EM01.cabi.org:9398
#   VEEAM_USER='cabi_uk\svc-grafana'
#   VEEAM_PASSWORD='...'
#   VEEAM_CURL_OPTS=-k
# Test:   ~/scripts/veeam-metrics.sh --dry-run
# Runs as CronJob monitoring/veeam-collector every 15 minutes (collectors-cronjobs.yaml).
set -uo pipefail
umask 077
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/veeam.env"
DRY=${1:-}
read -r -a COPTS <<<"${VEEAM_CURL_OPTS:--k}"
PG="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}'):9091}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
warn() { echo "$(date -u +%FT%T) WARNING: $*" >&2; }
esc() { local s=${1//\\/\\\\}; printf '%s' "${s//\"/\\\"}"; }   # for curl's -K config format
J="Accept: application/json"

OK=1
curl -s "${COPTS[@]}" --max-time 30 -D "$T/hdr" -o /dev/null -X POST \
  -K <(printf 'user = "%s:%s"\n' "$(esc "$VEEAM_USER")" "$(esc "$VEEAM_PASSWORD")") "$VEEAM_EM_URL/api/sessionMngr/?v=latest"
SID=$(awk -F': ' 'tolower($1)=="x-restsvcsessionid"{print $2}' "$T/hdr" | tr -d '\r')
if [ -z "$SID" ]; then
  warn "could not log in to Enterprise Manager at $VEEAM_EM_URL ($(head -1 "$T/hdr" 2>/dev/null | tr -d '\r'))"; OK=0
fi
get() { curl -s "${COPTS[@]}" --max-time 120 -H "X-RestSvcSessionId: $SID" -H "$J" "$VEEAM_EM_URL$1"; }

JQLIB='def esc: tostring | gsub("[\r\n\t]";" ") | gsub("^\\s+|\\s+$";"") | gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
def ts: if . == null or . == "" then 0 else (sub("\\.[0-9]+";"") | sub("Z$";"") | strptime("%Y-%m-%dT%H:%M:%S") | mktime) end;
def res: {"Success":0,"Warning":1,"Failed":2}[.] // -1;'

if [ "$OK" = 1 ]; then
  # 1. overview + job statistics
  get /api/reports/summary/overview > "$T/ov.json"
  get /api/reports/summary/job_statistics > "$T/js.json"
  if jq -e '.BackupServers != null' "$T/ov.json" >/dev/null 2>&1; then
    jq -r '"veeam_backup_servers \(.BackupServers)", "veeam_proxy_servers \(.ProxyServers)", "veeam_repository_servers \(.RepositoryServers)",
           "veeam_running_jobs \(.RunningJobs)", "veeam_scheduled_jobs \(.ScheduledJobs)",
           "veeam_vm_latest_state{result=\"success\"} \(.SuccessfulVmLastestStates)",
           "veeam_vm_latest_state{result=\"warning\"} \(.WarningVmLastestStates)",
           "veeam_vm_latest_state{result=\"failed\"} \(.FailedVmLastestStates)"' "$T/ov.json" >> "$T/m"
  else warn "overview call failed: $(head -c 200 "$T/ov.json")"; OK=0; fi
  jq -r 'select(.TotalJobRuns != null) | "veeam_job_runs{result=\"total\"} \(.TotalJobRuns)", "veeam_job_runs{result=\"success\"} \(.SuccessfulJobRuns)",
         "veeam_job_runs{result=\"warning\"} \(.WarningsJobRuns)", "veeam_job_runs{result=\"failed\"} \(.FailedJobRuns)",
         "veeam_job_max_duration_seconds \(.MaxJobDuration)"' "$T/js.json" >> "$T/m" 2>/dev/null

  # 2. repositories (the same repository can be listed by several backup servers - keep one line each)
  get /api/reports/summary/repository > "$T/repo.json"
  jq -r "$JQLIB"'(.Periods // []) | group_by([.Name, .Capacity])[] | min_by(.FreeSpace) |
     "repo=\"\(.Name|esc)\",capacity_tb=\"\(.Capacity / 1e12 | . * 10 | round / 10)\"" as $l |
     "veeam_repo_capacity_bytes{\($l)} \(.Capacity)", "veeam_repo_free_bytes{\($l)} \(.FreeSpace)", "veeam_repo_backup_bytes{\($l)} \(.BackupSize)"' \
     "$T/repo.json" >> "$T/m" 2>/dev/null || warn "repository call failed: $(head -c 200 "$T/repo.json")"

  # 3. recent job sessions -> latest result per job (the account cannot list jobs directly, sessions are enough).
#    Copy-job "Worker" sub-sessions (one per VM) are skipped - they repeat the parent job's result.
  : > "$T/sess.json"
  for page in 1 2; do
    get "/api/query?type=BackupJobSession&format=Entities&sortDesc=CreationTime&pageSize=500&page=$page" \
      | jq -c '.Entities.BackupJobSessions.BackupJobSessions[]? | select((.JobType // "") | test("Worker$") | not) | {job: .JobName, type: .JobType, state: .State, result: .Result,
               progress: .Progress, start: .CreationTimeUTC, end: .EndTimeUTC, msg: (.FailureMessage // ""),
               server: ([.Links[]? | select(.Type == "BackupServerReference") | .Name][0] // "")}' >> "$T/sess.json"
  done
  if [ -s "$T/sess.json" ]; then
    jq -rs "$JQLIB"'group_by([.server, .job])[] | sort_by(.start | ts) | reverse as $s | $s[0] as $latest |
      ([$s[] | select(.state != "Working" and (.result | res) >= 0)][0]) as $done |
      ([$s[] | select(.result == "Success" or .result == "Warning")][0]) as $good |
      "server=\"\($latest.server|esc)\",job_name=\"\($latest.job|esc)\",type=\"\($latest.type|esc)\"" as $l |
      (if $done then "veeam_job_last_result{\($l)} \($done.result | res)",
                     "veeam_job_last_end_timestamp{\($l)} \($done.end | ts)",
                     "veeam_job_last_duration_seconds{\($l)} \(($done.end | ts) - ($done.start | ts))" else empty end),
      (if $done and $done.result == "Failed" then "veeam_job_last_failure{\($l),message=\"\($done.msg | .[0:200] | esc)\"} 1" else empty end),
      (if $good then "veeam_job_last_success_timestamp{\($l)} \($good.end // $good.start | ts)" else empty end),
      "veeam_job_running{\($l)} \(if $latest.state == "Working" then 1 else 0 end)",
      (if $latest.state == "Working" then "veeam_job_progress_percent{\($l)} \($latest.progress)" else empty end),
      "veeam_job_sessions_seen{\($l)} \($s | length)"' "$T/sess.json" >> "$T/m" || { warn "could not parse sessions"; OK=0; }
  else warn "session query returned nothing"; OK=0; fi

  # log off (sessions also expire on their own)
  LOC=$(awk -F': ' 'tolower($1)=="location"{print $2}' "$T/hdr" | tr -d '\r')
  [ -n "$LOC" ] && curl -s "${COPTS[@]}" --max-time 10 -X DELETE -H "X-RestSvcSessionId: $SID" "$LOC" >/dev/null 2>&1
fi

[ "$OK" = 1 ] || : > "$T/m"   # keep the last good data in the Pushgateway; only report this run failed
echo "veeam_up $OK" >> "$T/m"
echo "veeam_collector_last_run_timestamp $(date +%s)" >> "$T/m"
LC_ALL=C sort -u -o "$T/m" "$T/m"
# one line per series: the Pushgateway rejects the whole push if a name+labels pair appears twice with different values
awk '{k=$0; sub(/ [^ ]+$/, "", k); if (!seen[k]++) print}' "$T/m" > "$T/m2" && mv "$T/m2" "$T/m"

if [ "$DRY" = "--dry-run" ]; then cat "$T/m"; exit 0; fi
METHOD=$([ "$OK" = 1 ] && echo PUT || echo POST)
CODE=$(curl -s --max-time 20 -o "$T/resp" -w '%{http_code}' -X "$METHOD" --data-binary @"$T/m" "$PG/metrics/job/veeam")
case "$CODE" in 2*) ;; *) warn "push to Pushgateway failed (HTTP $CODE): $(head -c 300 "$T/resp")";; esac

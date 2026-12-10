#!/usr/bin/env bash
# Microsoft security posture -> Pushgateway (job="mssecurity") for the Microsoft Security dashboard. Read-only.
# Sources (each optional - a section that is not licensed / not permitted is skipped and reported as ms_section_ok=0):
#   Microsoft Graph : Secure Score, Defender XDR incidents + alerts, Intune device compliance, Entra ID risky users
#   Defender for Endpoint API : exposure score, device configuration score, devices by risk / exposure / health
# App registration (application permissions, admin consent):
#   Microsoft Graph   : SecurityIncident.Read.All, SecurityAlert.Read.All, SecurityEvents.Read.All,
#                       DeviceManagementManagedDevices.Read.All, IdentityRiskyUser.Read.All
#   WindowsDefenderATP: Machine.Read.All, Score.Read.All
# Credentials file (mssecurity.env):  MS_TENANT_ID=...  MS_CLIENT_ID=...  MS_CLIENT_SECRET='...'
#   ~/scripts/ms-security-metrics.sh --discover   show what each section returns (counts + HTTP status)
#   ~/scripts/ms-security-metrics.sh --dry-run    print metrics, push nothing
# Runs as CronJob monitoring/ms-security-collector every 15 minutes.
set -uo pipefail
umask 077
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/mssecurity.env"
MODE=${1:-}
PG="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}'):9091}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
warn() { echo "$(date -u +%FT%T) WARNING: $*" >&2; }
GRAPH=https://graph.microsoft.com/v1.0
MDE=https://api.securitycenter.microsoft.com/api

token() { # scope
  curl -s --max-time 30 -X POST "https://login.microsoftonline.com/$MS_TENANT_ID/oauth2/v2.0/token" \
    --data-urlencode grant_type=client_credentials --data-urlencode "client_id=$MS_CLIENT_ID" \
    --data-urlencode client_secret@<(printf '%s' "$MS_CLIENT_SECRET") --data-urlencode "scope=$1" \
    | jq -r '.access_token // empty' 2>/dev/null; }

# get all pages of a list into one JSON array file; returns the HTTP status of the first failing page (200 if fine)
fetch() { # token url outfile [maxpages]
  local tok=$1 url=$2 out=$3 max=${4:-20} n=0 code
  echo '[]' > "$out"
  while [ -n "$url" ] && [ "$n" -lt "$max" ]; do
    code=$(curl -s --max-time 90 -o "$T/page" -w '%{http_code}' -H "Authorization: Bearer $tok" -H "ConsistencyLevel: eventual" "$url")
    [ "$code" = 200 ] || { echo "$code"; return; }
    jq -s '.[0] + (.[1].value // [])' "$out" "$T/page" > "$out.tmp" && mv "$out.tmp" "$out"
    url=$(jq -r '."@odata.nextLink" // empty' "$T/page"); n=$((n+1))
  done
  echo 200; }
fetch1() { curl -s --max-time 60 -o "$3" -w '%{http_code}' -H "Authorization: Bearer $1" "$2"; }   # single object

OK=1; declare -A SEC
GT=$(token https://graph.microsoft.com/.default)
[ -n "$GT" ] || { warn "could not get a Microsoft Graph token (tenant/client id/secret, or secret expired?)"; OK=0; }
MT=$(token https://api.securitycenter.microsoft.com/.default)

since=$(date -u -d '24 hours ago' +%FT%TZ)
if [ -n "$GT" ]; then
  SEC[securescore]=$(fetch "$GT" "$GRAPH/security/secureScores?\$top=1" "$T/score.json" 1)
  SEC[incidents]=$(fetch "$GT" "$GRAPH/security/incidents?\$filter=status%20ne%20'resolved'&\$top=50" "$T/inc.json" 10)
  SEC[alerts_open]=$(fetch "$GT" "$GRAPH/security/alerts_v2?\$filter=status%20ne%20'resolved'&\$top=500" "$T/alo.json" 10)
  SEC[alerts_24h]=$(fetch "$GT" "$GRAPH/security/alerts_v2?\$filter=createdDateTime%20ge%20$since&\$top=500" "$T/al24.json" 10)
  SEC[intune]=$(fetch "$GT" "$GRAPH/deviceManagement/managedDevices?\$select=deviceName,complianceState,operatingSystem,lastSyncDateTime,userPrincipalName&\$top=999" "$T/intune.json" 30)
  SEC[riskyusers]=$(fetch "$GT" "$GRAPH/identityProtection/riskyUsers?\$filter=riskState%20eq%20'atRisk'%20or%20riskState%20eq%20'confirmedCompromised'&\$top=500" "$T/risky.json" 5)
fi
if [ -n "$MT" ]; then
  SEC[mde_exposure]=$(fetch1 "$MT" "$MDE/exposureScore" "$T/exp.json")
  SEC[mde_config]=$(fetch1 "$MT" "$MDE/configurationScore" "$T/cfg.json")
  SEC[mde_machines]=$(fetch "$MT" "$MDE/machines" "$T/machines.json" 10)
else
  SEC[mde_exposure]=token; SEC[mde_config]=token; SEC[mde_machines]=token
fi

if [ "$MODE" = "--discover" ]; then
  for s in securescore incidents alerts_open alerts_24h intune riskyusers mde_exposure mde_config mde_machines; do
    f=""; case $s in securescore) f=score;; incidents) f=inc;; alerts_open) f=alo;; alerts_24h) f=al24;; intune) f=intune;; riskyusers) f=risky;; mde_machines) f=machines;; esac
    n=$([ -n "$f" ] && [ -s "$T/$f.json" ] && jq length "$T/$f.json" || echo "-")
    printf '%-14s HTTP %-6s items %s\n' "$s" "${SEC[$s]:-skipped}" "$n"
  done
  echo "(403 = permission missing or not admin-consented; 404/400 on riskyUsers = no Entra ID P2; 'token' = Defender for Endpoint permissions/licence missing)"
  [ -s "$T/score.json" ] && jq -c '.[0] | {currentScore, maxScore, createdDateTime, cats: ([.controlScores[]?.controlCategory] | unique)}' "$T/score.json"
  [ -s "$T/inc.json" ] && jq -c '.[0] | {severity, status, displayName, createdDateTime}' "$T/inc.json"
  [ -s "$T/machines.json" ] && jq -c '.[0] | {computerDnsName, osPlatform, healthStatus, riskScore, exposureLevel, lastSeen}' "$T/machines.json"
  exit 0
fi

JQLIB='def esc: tostring | gsub("[\r\n\t]";" ") | gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
def ts: if . == null or . == "" then 0 else (sub("\\.[0-9]+";"") | sub("(Z|\\+00:00)$";"") | strptime("%Y-%m-%dT%H:%M:%S") | mktime) end;
def lc: (. // "unknown") | tostring | ascii_downcase;'
M="$T/m"; : > "$M"
ok() { echo "ms_section_ok{section=\"$1\"} $([ "${SEC[$1]:-}" = 200 ] && echo 1 || echo 0)" >> "$M"; [ "${SEC[$1]:-}" = 200 ]; }

if ok securescore; then jq -r "$JQLIB"'.[0] // empty |
   "ms_secure_score_current \(.currentScore)", "ms_secure_score_max \(.maxScore)",
   "ms_secure_score_percent \(if .maxScore > 0 then (.currentScore / .maxScore * 100) else 0 end)",
   (.averageComparativeScores[]? | "ms_secure_score_comparative{basis=\"\(.basis|esc)\"} \(.averageScore)"),
   ((.controlScores // []) | group_by(.controlCategory)[] | "ms_secure_score_category_points{category=\"\(.[0].controlCategory|esc)\"} \(map(.score // 0) | add)")' "$T/score.json" >> "$M"; fi
if ok incidents; then jq -r "$JQLIB"'
   (group_by([(.severity|lc), (.status|lc)])[] | "ms_incidents_open{severity=\"\(.[0].severity|lc)\",status=\"\(.[0].status|lc)\"} \(length)"),
   (sort_by(.createdDateTime) | reverse | .[0:50][] |
     "ms_incident_open_created_timestamp{id=\"\(.id|esc)\",name=\"\(.displayName // "" | .[0:120] | esc)\",severity=\"\(.severity|lc)\",status=\"\(.status|lc)\",assigned=\"\(.assignedTo // "" | esc)\",url=\"\(.incidentWebUrl // "" | esc)\"} \(.createdDateTime | ts)")' "$T/inc.json" >> "$M"; fi
if ok alerts_open; then jq -r "$JQLIB"'group_by([(.severity|lc), (.serviceSource|tostring)])[] |
   "ms_alerts_open{severity=\"\(.[0].severity|lc)\",source=\"\(.[0].serviceSource // "unknown" | esc)\"} \(length)"' "$T/alo.json" >> "$M"; fi
if ok alerts_24h; then jq -r "$JQLIB"'group_by([(.severity|lc), (.serviceSource|tostring)])[] |
   "ms_alerts_24h{severity=\"\(.[0].severity|lc)\",source=\"\(.[0].serviceSource // "unknown" | esc)\"} \(length)"' "$T/al24.json" >> "$M"; fi
if ok intune; then jq -r "$JQLIB"'(now - 30*86400) as $stale |
   (group_by([(.complianceState|lc), (.operatingSystem // "unknown")])[] | "ms_intune_devices{compliance=\"\(.[0].complianceState|lc)\",os=\"\(.[0].operatingSystem // "unknown" | esc)\"} \(length)"),
   "ms_intune_devices_stale_30d \([.[] | select((.lastSyncDateTime | ts) < $stale)] | length)",
   ([.[] | select((.complianceState|lc) == "noncompliant")] | sort_by(.lastSyncDateTime) | reverse | .[0:200][] |
     "ms_intune_noncompliant_last_sync_timestamp{device=\"\(.deviceName // "" | esc)\",user=\"\(.userPrincipalName // "" | esc)\",os=\"\(.operatingSystem // "" | esc)\"} \(.lastSyncDateTime | ts)")' "$T/intune.json" >> "$M"; fi
if ok riskyusers; then jq -r "$JQLIB"'(group_by(.riskLevel|lc)[] | "ms_risky_users{level=\"\(.[0].riskLevel|lc)\"} \(length)"),
   "ms_risky_users_total \(length)",
   (.[0:100][] | "ms_risky_user_updated_timestamp{user=\"\(.userPrincipalName // .userDisplayName // "" | esc)\",level=\"\(.riskLevel|lc)\",state=\"\(.riskState|lc)\"} \(.riskLastUpdatedDateTime | ts)")' "$T/risky.json" >> "$M"; fi
if ok mde_exposure; then jq -r '"ms_mde_exposure_score \(.score)"' "$T/exp.json" >> "$M"; fi
if ok mde_config; then jq -r '"ms_mde_configuration_score \(.score)"' "$T/cfg.json" >> "$M"; fi
if ok mde_machines; then jq -r "$JQLIB"'(group_by(.riskScore|lc)[] | "ms_mde_machines_by_risk{risk=\"\(.[0].riskScore|lc)\"} \(length)"),
   (group_by(.exposureLevel|lc)[] | "ms_mde_machines_by_exposure{exposure=\"\(.[0].exposureLevel|lc)\"} \(length)"),
   (group_by(.healthStatus|lc)[] | "ms_mde_machines_by_health{health=\"\(.[0].healthStatus|lc)\"} \(length)"),
   ([.[] | select((.riskScore|lc) == "high" or (.exposureLevel|lc) == "high")] | .[0:100][] |
     "ms_mde_machine_high_last_seen_timestamp{machine=\"\(.computerDnsName // .id | esc)\",os=\"\(.osPlatform // "" | esc)\",risk=\"\(.riskScore|lc)\",exposure=\"\(.exposureLevel|lc)\",health=\"\(.healthStatus|lc)\"} \(.lastSeen | ts)")' "$T/machines.json" >> "$M"; fi

for s in "${!SEC[@]}"; do [ "${SEC[$s]}" = 200 ] || warn "section $s skipped (HTTP ${SEC[$s]})"; done
[ "$OK" = 1 ] || : > "$M"
echo "ms_security_up $OK" >> "$M"
echo "ms_security_collector_last_run_timestamp $(date +%s)" >> "$M"
LC_ALL=C sort -u -o "$M" "$M"
awk '{k=$0; sub(/ [^ ]+$/, "", k); if (!seen[k]++) print}' "$M" > "$M.2" && mv "$M.2" "$M"
if [ "$MODE" = "--dry-run" ]; then cat "$M"; exit 0; fi
CODE=$(curl -s --max-time 20 -o "$T/resp" -w '%{http_code}' -X "$([ "$OK" = 1 ] && echo PUT || echo POST)" --data-binary @"$M" "$PG/metrics/job/mssecurity")
case "$CODE" in 2*) ;; *) warn "push to Pushgateway failed (HTTP $CODE): $(head -c 300 "$T/resp")";; esac

#!/usr/bin/env bash
###############################################################################
# aks-health-summary.sh
# AKS health report emailed to the platform team (HTML + plain text).
# Same layout and delivery as k8s-health-summary.sh (on-prem), with the
# on-prem-only checks (etcd, Longhorn, MetalLB, Rancher, Prometheus...) replaced
# by Azure / AKS checks:
#   - AKS control plane, node pools, node image and Kubernetes version support
#   - Log Analytics ingestion (GB/day, spike vs normal, approx cost)
#   - Log floods (containers writing an abnormal number of lines)
#   - RabbitMQ queues: missing consumers, half-connected apps, stalled
#     (poison) messages, backlogs, broker alarms
#   - Busy-looping pods (CPU near a full core)
#   - AKS Backup snapshots + backup job failures
#   - cert-manager certificates, stuck ACME challenges / leftover solver pods
#   - Live HTTPS check of every Ingress hostname (the certificate visitors actually see)
#   - CronJobs that failed or have stopped running
#   - Seq health and disk, Log Analytics plan / retention / daily cap
#
# Usage:  aks-health-summary.sh [--dry-run]
#         --dry-run   print the text report instead of emailing it
#                     (the HTML version is always saved to $STATE_DIR/last-report.html)
#
# Exit codes: 0 = healthy, 1 = attention required, 2 = API / Azure unreachable
# Requires:   az (+ log-analytics extension), kubectl, kubelogin, jq, flock, openssl, curl,
#             sendmail (falls back to plain-text 'mail')
#
# One-off setup on the host that runs it (see notes at the bottom of this file).
###############################################################################

set -uo pipefail

# cron runs with a minimal environment
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
# Always use the dedicated AKS kubeconfig, never whatever KUBECONFIG the shell has
# (on the on-prem master that would point at the on-prem cluster)
AKS_KUBECONFIG="${AKS_KUBECONFIG:-$HOME/.kube/aks-production.config}"
export KUBECONFIG="$AKS_KUBECONFIG"
export AZURE_CORE_ONLY_SHOW_ERRORS=true
export AZURE_EXTENSION_USE_DYNAMIC_INSTALL=no

##############################################################################
# CONFIG
##############################################################################

RECIPIENTS=(s.evans@cabi.org s.steele@cabi.org p.barton@cabi.org)
MAIL_FROM=""                       # e.g. "AKS Health <aks-health@cabi.org>"; empty = system default
SENDMAIL="${SENDMAIL:-/usr/sbin/sendmail}"

STATE_DIR="$HOME/aks-health"
POD_GRACE_SECONDS=600    # ignore Pending/ContainerCreating/NotReady pods younger than this
KUBECTL_TIMEOUT=30s
AZ_TIMEOUT=120           # seconds per az call

# Azure / AKS
AZ_SUBSCRIPTION=5fe68b07-2c76-43d6-82e7-cf27c270d878     # WIRE Project
AKS_RG=production-aks
AKS_NAME=aks-production

# Log Analytics workspace used by Container Insights
LA_RG=production-aks
LA_WORKSPACE=log-lzs-uksouth-infra-jwp
LA_DAILY_WARN_GB=5        # yesterday / today's projection above this = warning
LA_DAILY_CRIT_GB=10       # ...above this = failed
LA_SPIKE_FACTOR=2         # yesterday more than N x the normal = warning
                          # ("normal" = 25th percentile of the previous 14 days, so a multi-day spike doesn't hide itself)
LA_PRICE_PER_GB=2.30      # approx pay-as-you-go price per GB (GBP) - check your rate card
LOG_FLOOD_LINES_15M=100000   # a pod writing more lines than this in 15 min is flagged
                             # (gaia-hfpackager did ~4,000,000 on 14 Oct 2026; normal is < 1,000)

# Busy-loop detection: pods using at least this much CPU (millicores)
BUSY_POD_MILLICORES=900

# Node CPU / memory (kubectl top) and disk (Container Insights), % used
NODE_CPU_WARN=80;  NODE_CPU_CRIT=95
NODE_MEM_WARN=85;  NODE_MEM_CRIT=92
NODE_DISK_WARN=85; NODE_DISK_CRIT=92

# RabbitMQ: namespaces to check, the name pattern of the RabbitMQ StatefulSet,
# and the container to exec into. Queues are matched to the Deployment with the
# same name in the same namespace (that's the convention in production).
RABBIT_NAMESPACES=(production)
RABBIT_NAME_REGEX='^rabbit'
RABBIT_CONTAINER=rabbitmq
QUEUE_BACKLOG_WARN=100       # messages waiting in a queue above this = warning
QUEUE_GROWTH_WARN=100        # backlog grew by more than this since the last run = warning
QUEUE_IGNORE_REGEX='^cabi-devops-ansmetricsapplication$'   # queues not to check (this app doesn't consume its queue)
# Batch queues (emptied on a schedule): warn only when ready messages go ABOVE this limit; no growth/backlog warnings.
# Format: JSON {"<namespace>/<queue>": limit, ...}
QUEUE_LIMITS='{"production/publishingprocess-anijatspkger-batchworkerservice": 6000}'

# AKS Backup: resource group holding the backup snapshots, and the backup vault
BACKUP_RG=production-aks
BACKUP_VAULT=production-aks-vault
BACKUP_SNAPSHOT_PREFIX='snapshot-'
BACKUP_MAX_AGE_HOURS=26      # newest snapshot older than this = backups have stopped

# cert-manager
CERT_WARN_DAYS=14        # cert-manager renews LE certs at 30 days left, so warn below that
CERT_STALE_DAYS=90       # certs expired longer than this are listed separately as probably-retired sites
ACME_STUCK_SECONDS=3600  # ACME challenges / solver pods older than this = renewal stuck

# Kubernetes version: while an upgrade is planned, the version line shows PLANNED (blue, not counted as a problem)
# with this text instead of DEGRADED/FAILED. Empty it once upgraded. After K8S_UPGRADE_PLANNED_UNTIL it alerts again.
K8S_UPGRADE_PLANNED='upgrade planned - work plan W004 (dev, staging and AKS to a supported version), due 30 Nov 2026'
K8S_UPGRADE_PLANNED_UNTIL=2026-12-31

# Dashboard linked from the button at the bottom of the email
DASH_URL="https://internal-grafana.cabi.org/d/cabi-aks-health"
DASH_NAME="AKS Health"

# Websites: every hostname in the cluster's Ingress rules is checked over HTTPS from this host -
# the certificate visitors actually see, whether DNS points at this cluster, and the HTTP status.
SITE_CHECK_ENABLED=true
SITE_EXCLUDE_REGEX='^cabi\.org$|^admin\.cropappindex\.org$'   # hostnames not to check, e.g. '^test\.|\.internal$'
                                    # cabi.org: no longer hosted on AKS or on-prem (16 Nov 2026)
SITE_TIMEOUT=10              # seconds per site
SITE_PARALLEL=8              # sites checked at the same time
SITE_HTTP_ONLY_CHECK=true    # hosts with no TLS on their Ingress are checked over HTTP (port 80) instead of HTTPS
SITE_DNS_SERVER=''           # e.g. 1.1.1.1 to resolve names the way the public internet does (needs dig);
                             # empty = this host's DNS (internal/split DNS may give different answers)

# CronJobs: a job is flagged if its last run failed, or it hasn't succeeded within its expected
# interval (worked out from the schedule: daily = 26h, weekly = 8d, monthly = 32d, quarterly = 95d, yearly = 368d)
CRONJOB_IGNORE_REGEX=''      # "namespace/name" regex of cronjobs not to check

# Seq: every Deployment/StatefulSet whose name matches this regex is checked
SEQ_NAME_REGEX='(^|-)seq($|-)'
SEQ_DATA_PATH=/data          # Seq's storage path inside the container (checked with df)
SEQ_DISK_WARN=80; SEQ_DISK_CRIT=95

# Warning events to leave out of the events list (noise), regex on the event reason
EVENT_IGNORE_REASONS='^ProbeWarning$'

# Ingress controllers: whichever of these namespaces exist are checked
INGRESS_NAMESPACES=(ingress-nginx app-routing-system)

# Known issues: pods you've acknowledged. They are listed in a separate "Known / Ignored" section
# and don't count towards ATTENTION REQUIRED. Each entry is a regex matched against "namespace/pod".
# Remove an entry once the problem is fixed.
KNOWN_ISSUE_PODS=(
    # 'production/some-app-.*'          # reason, date
)

DRY_RUN=false
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

CURRENT_FAILED="$STATE_DIR/current-failed.txt"
PREVIOUS_FAILED="$STATE_DIR/failed-pods.last"
QUEUE_STATE="$STATE_DIR/queues.last.json"

mkdir -p "$STATE_DIR"
touch "$PREVIOUS_FAILED"

# Only one run at a time
exec 9>"$STATE_DIR/.lock"
flock -n 9 || { echo "Another run is already in progress" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
REPORT_TXT="$WORK/report.txt"
REPORT_HTML="$WORK/report.html"
: > "$WORK/errors.txt"

for bin in kubectl jq az; do
    command -v "$bin" >/dev/null || { echo "Missing dependency: $bin" >&2; exit 2; }
done

##############################################################################
# GENERAL HELPERS
##############################################################################

k() { kubectl --request-timeout="$KUBECTL_TIMEOUT" "$@"; }

# azj az-args...  -> JSON on stdout (nothing + return 1 on failure; error saved)
azj() {
    local out
    if out=$(timeout "$AZ_TIMEOUT" az "$@" -o json 2>>"$WORK/errors.txt"); then
        printf '%s' "$out"
    else
        echo "az $1 $2 failed" >> "$WORK/errors.txt"
        return 1
    fi
}
azs() { azj "$@" --subscription "$AZ_SUBSCRIPTION"; }

# fetch NAME kubectl-args...  -> $WORK/NAME.json (empty list on failure, returns 1)
fetch() {
    local out="$WORK/$1.json"; shift
    if ! k get "$@" -o json > "$out" 2>>"$WORK/errors.txt"; then
        echo '{"items":[]}' > "$out"
        return 1
    fi
}

count() { [[ -z "$1" ]] && echo 0 || printf '%s\n' "$1" | wc -l; }

# Return the worse of two statuses
worst() {
    rank() { case $1 in HEALTHY|DISABLED|INFO|PLANNED) echo 0;; DEGRADED|UNKNOWN) echo 1;; MISSING) echo 2;; *) echo 3;; esac; }
    if (( $(rank "$1") >= $(rank "$2") )); then echo "$1"; else echo "$2"; fi
}

PROBLEMS=0
PLATFORM_TSV=""
SERVICE_TSV=""
PUSHGATEWAY_URL=http://10.110.224.19:9091
CABI_JOB=aks-health-summary
source /home/its/scripts/cabi-push-metrics.sh
record() {  # record platform|service NAME STATUS [DETAIL]
    component "$2" "$3" "${4:-}"
    local row
    row=$(printf '%s\t%s\t%s' "$2" "$3" "${4:-}")
    if [[ $1 == platform ]]; then PLATFORM_TSV+="$row"$'\n'; else SERVICE_TSV+="$row"$'\n'; fi
    [[ $3 == HEALTHY || $3 == DISABLED || $3 == INFO || $3 == PLANNED ]] || PROBLEMS=$((PROBLEMS + 1))
}

JQ_AGE='def hage: if . < 3600 then "\((./60)|floor)m" elif . < 259200 then "\((./3600)|floor)h" else "\((./86400)|floor)d" end;'
# Azure timestamps look like 2026-10-13T19:03:01.6029447+00:00 - make them parseable by jq
JQ_TS='def azts: sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601;'

##############################################################################
# OUTPUT HELPERS (text + HTML)  - identical to k8s-health-summary.sh
##############################################################################

FMT=text

colour_for() {   # NOC/SOC email palette
    case $1 in
        HEALTHY|OK)               echo "#27ae60" ;;
        INFO|PLANNED)             echo "#1f6feb" ;;
        DISABLED)                 echo "#7f8c8d" ;;
        DEGRADED|UNKNOWN|WARNING) echo "#e67e22" ;;
        *)                        echo "#c0392b" ;;
    esac
}

esc() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

FONT="font-family:Arial,Helvetica,sans-serif;"
H_STYLE="${FONT}font-size:15px;font-weight:bold;color:#222222;margin:18px 0 4px 0;padding-bottom:2px;border-bottom:2px solid #1f3864;"
TBL_STYLE="border-collapse:collapse;${FONT}font-size:12px;"
TH_STYLE="background:#f2f2f2;color:#222222;text-align:left;padding:4px 6px;"
TD_STYLE="padding:4px 6px;border-bottom:1px solid #eeeeee;color:#222222;vertical-align:top;word-break:break-word;overflow-wrap:anywhere;"
EMPTY_STYLE="${FONT}font-size:12px;color:#999999;margin:4px 0;"
PRE_STYLE="font-family:Consolas,Menlo,monospace;font-size:11px;background:#f5f5f5;border:1px solid #e0e0e0;padding:8px;margin:4px 0;white-space:pre;"

text_cols() {
    awk -F'\t' '{ for (i = 1; i <= NF; i++) { c[NR, i] = $i; if (length($i) > w[i]) w[i] = length($i) }
                   if (NF > n) n = NF }
         END   { for (j = 1; j <= NR; j++) { l = ""
                     for (i = 1; i <= n; i++) l = l sprintf("%-" w[i] "s  ", c[j, i])
                     sub(/ +$/, "", l); print l } }'
}

text_title() { echo; echo "$1"; printf '%*s\n' "${#1}" '' | tr ' ' '-'; }

# out_table TITLE HEADER(tsv, may be "") DATA(tsv) [EMPTY_MSG] [HIGHLIGHT_COL]
out_table() {
    local title=$1 header=$2 data=$3 empty=${4:-None} hl=${5:-0}
    if [[ $FMT == text ]]; then
        text_title "$title"
        if [[ -z $data ]]; then echo "$empty"; return; fi
        { [[ -n $header ]] && printf '%s\n' "$header"; printf '%s\n' "$data"; } | text_cols
        return
    fi
    printf '<h3 style="%s">%s</h3>\n' "$H_STYLE" "$(esc <<<"$title")"
    if [[ -z $data ]]; then printf '<p style="%s">%s</p>\n' "$EMPTY_STYLE" "$empty"; return; fi
    { [[ -n $header ]] && printf '%s\n' "$header"; printf '%s\n' "$data"; } |
    awk -F'\t' -v hashdr="$([[ -n $header ]] && echo 1 || echo 0)" -v hl="$hl" \
        -v tbl="$TBL_STYLE" -v th="$TH_STYLE" -v td="$TD_STYLE" '
        function esc(s) { gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s); gsub(/>/, "\\&gt;", s); return s }
        BEGIN { printf "<table role=\"presentation\" width=\"100%%\" cellpadding=\"0\" cellspacing=\"0\" style=\"%s\">\n", tbl }
        NR == 1 && hashdr == 1 {
            printf "<tr>\n"; for (i = 1; i <= NF; i++) printf "<th style=\"%s\">%s</th>\n", th, esc($i); print "</tr>"; next
        }
        {
            bg = (r++ % 2) ? "#fafafa" : "#ffffff"
            printf "<tr bgcolor=\"%s\">\n", bg
            for (i = 1; i <= NF; i++) {
                s = td; if (i == hl) s = s "color:#c62828;font-weight:bold;"
                printf "<td style=\"%s\">%s</td>\n", s, esc($i)
            }
            print "</tr>"
        }
        END { print "</table>" }'
}

# out_status TITLE DATA(tsv: name, status, detail)
out_status() {
    if [[ $FMT == text ]]; then
        text_title "$1"
        printf '%s' "$2" | awk -F'\t' 'NF { printf "%-30s %-9s %s\n", $1, $2, $3 }'
        return
    fi
    printf '<h3 style="%s">%s</h3>\n' "$H_STYLE" "$1"
    printf '<table role="presentation" width="100%%" cellpadding="0" cellspacing="0" style="%s">\n' "$TBL_STYLE"
    printf '%s' "$2" | while IFS= read -r line; do
        [[ -z $line ]] && continue
        local name st detail c
        name=${line%%$'\t'*}; line=${line#*$'\t'}
        st=${line%%$'\t'*};   detail=${line#*$'\t'}
        c=$(colour_for "$st")
        printf '<tr>\n<td width="150" style="%s">%s</td>\n' "$TD_STYLE" "$(esc <<<"$name")"
        printf '<td width="110" style="%s"><span style="background:%s;color:#ffffff;font-weight:bold;font-size:10px;padding:1px 6px;border-radius:3px;">%s</span></td>\n' "$TD_STYLE" "$c" "$st"
        printf '<td style="%scolor:#616161;">%s</td>\n</tr>\n' "$TD_STYLE" "$(esc <<<"$detail")"
    done
    echo '</table>'
}

# out_pre TITLE TEXT [EMPTY_MSG]
out_pre() {
    if [[ $FMT == text ]]; then
        text_title "$1"; if [[ -n $2 ]]; then printf '%s\n' "$2"; else echo "${3:-None}"; fi
        return
    fi
    printf '<h3 style="%s">%s</h3>\n' "$H_STYLE" "$(esc <<<"$1")"
    if [[ -z $2 ]]; then printf '<p style="%s">%s</p>\n' "$EMPTY_STYLE" "${3:-None}"; return; fi
    printf '<pre style="%s">%s</pre>\n' "$PRE_STYLE" "$(esc <<<"$2")"
}

# out_tiles DATA(tsv: name, value, status) - row of NOC-style coloured number tiles (HTML only)
out_tiles() {
    [[ $FMT == html ]] || return 0
    printf '<table role="presentation" cellspacing="4" style="%sborder-collapse:separate;width:100%%;table-layout:fixed;font-size:12px;margin-top:8px;"><tr>\n' "$FONT"
    printf '%s\n' "$1" | while IFS=$'\t' read -r name val st; do
        [[ -z $name ]] && continue
        local c; c=$(colour_for "$st")
        printf '<td bgcolor="%s" style="%spadding:8px 10px;border:1px solid #dddddd;text-align:center;vertical-align:top;background:%s;color:#ffffff;"><div style="font-size:11px;">%s</div><div style="font-size:24px;font-weight:bold;line-height:30px;">%s</div></td>\n' \
            "$c" "$FONT" "$c" "$(esc <<<"$name")" "$(esc <<<"$val")"
    done
    echo '</tr></table>'
}

html_open() {  # html_open STATUS_COLOUR "TITLE: STATUS" SUBLINE   (NOC/SOC email style)
    local title=$2 st=""
    [[ $2 == *": "* ]] && { title=${2%%: *}; st=${2#*: }; }
    cat <<HTML_HEAD
<!DOCTYPE html>
<html><head><meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head>
<body style="margin:0;padding:12px;background:#ffffff;">
<div style="${FONT}font-size:13px;color:#222222;max-width:950px;">
<div style="border-left:6px solid $1;padding:6px 12px;">
  <div style="font-size:18px;font-weight:bold;">$(esc <<<"$title")$([[ -n $st ]] && printf ' - <span style="color:%s">%s</span>' "$1" "$(esc <<<"$st")")</div>
  <div style="color:#555555;">$(esc <<<"$3")</div>
</div>
HTML_HEAD
}

html_close() {
    cat <<HTML_FOOT
<p style="margin-top:16px;${FONT}"><a href="$DASH_URL" style="background:#1f6feb;color:#ffffff;padding:6px 12px;border-radius:4px;text-decoration:none;">Open the $DASH_NAME dashboard</a></p>
<p style="${FONT}color:#888888;font-size:11px;border-top:1px solid #dddddd;padding-top:6px;">Generated by $(esc <<<"$0") on $(hostname). The dashboard shows the same checks, live.</p>
</div>
</body></html>
HTML_FOOT
}

##############################################################################
# DELIVERY
##############################################################################

build_mime() {  # build_mime SUBJECT
    local b="=_aks_health_$(date +%s)_$$"
    local to; to=$(printf '%s, ' "${RECIPIENTS[@]}"); to=${to%, }
    printf 'To: %s\n' "$to"
    [[ -n $MAIL_FROM ]] && printf 'From: %s\n' "$MAIL_FROM"
    printf 'Subject: %s\n' "$1"
    printf 'Date: %s\n' "$(date -R)"
    printf 'MIME-Version: 1.0\n'
    printf 'Content-Type: multipart/alternative; boundary="%s"\n\n' "$b"
    printf 'This is a multi-part message in MIME format.\n\n'
    printf -- '--%s\nContent-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n\n' "$b"
    cat "$REPORT_TXT"
    printf -- '\n--%s\nContent-Type: text/html; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n\n' "$b"
    cat "$REPORT_HTML"
    printf -- '\n--%s--\n' "$b"
}

send_report() {  # send_report SUBJECT
    cp "$REPORT_HTML" "$STATE_DIR/last-report.html" 2>/dev/null
    if $DRY_RUN; then
        echo "Subject: $1"; echo; cat "$REPORT_TXT"
        echo; echo "(HTML version saved to $STATE_DIR/last-report.html)"
    elif [[ -x $SENDMAIL ]]; then
        build_mime "$1" | "$SENDMAIL" -t -oi
    else
        echo "sendmail not found at $SENDMAIL - sending plain text via mail" >&2
        mail -s "$1" "${RECIPIENTS[@]}" < "$REPORT_TXT"
    fi
}

critical_exit() {  # critical_exit HEADLINE DETAIL-TEXT
    { echo "$1"; echo "$RUN_DATE"; echo; echo "$2"; } > "$REPORT_TXT"
    {
        FMT=html
        html_open "#b71c1c" "CRITICAL: $1" "$CLUSTER · $RUN_DATE"
        out_pre "Errors" "$2"
        html_close
    } > "$REPORT_HTML"
    send_report "[$CLUSTER] AKS Health - CRITICAL: $1"
    exit 2   # state files deliberately left untouched
}

##############################################################################
# COLLECT
##############################################################################

CLUSTER=$AKS_NAME
RUN_DATE=$(date '+%a %d %b %Y %H:%M %Z')

# Azure login (service principal / managed identity - see setup notes)
if ! azj account show --subscription "$AZ_SUBSCRIPTION" >/dev/null; then
    critical_exit "Azure CLI not logged in" "$(cat "$WORK/errors.txt")

Log in again on this host:
  az login --use-device-code
  az account set --subscription $AZ_SUBSCRIPTION"
fi

if ! fetch nodes nodes || ! fetch pods pods -A; then
    critical_exit "Kubernetes API unreachable" "$(cat "$WORK/errors.txt")"
fi

fetch deploy deployments -A
fetch sts    statefulsets -A
fetch ds     daemonsets -A
fetch pvc    pvc -A
fetch events events -A --field-selector type=Warning
fetch svc    services -A
fetch ing    ingresses -A
fetch cron   cronjobs -A
fetch jobs   jobs -A
CERTS_OK=true;  fetch certs certificates.cert-manager.io -A        || CERTS_OK=false
fetch challenges challenges.acme.cert-manager.io -A 2>/dev/null    || true

TOP_NODES=$(k top nodes 2>/dev/null)
TOP_PODS_ALL=$(k top pods -A --no-headers 2>/dev/null)
TOP_CPU=$(k top pods -A --sort-by=cpu 2>/dev/null | head -16)
TOP_MEM=$(k top pods -A --sort-by=memory 2>/dev/null | head -16)

AKS_JSON=$(azs aks show -g "$AKS_RG" -n "$AKS_NAME") || AKS_JSON='{}'
AKS_LOCATION=$(jq -r '.location // "uksouth"' <<<"$AKS_JSON")

LA_WS_JSON=$(azs monitor log-analytics workspace show -g "$LA_RG" -n "$LA_WORKSPACE") || LA_WS_JSON='{}'
LA_ID=$(jq -r '.customerId // empty' <<<"$LA_WS_JSON")
la_query() {  # la_query KQL -> JSON array of rows (string values), "[]" on failure
    local out
    if [[ -n $LA_ID ]] && out=$(timeout "$AZ_TIMEOUT" az monitor log-analytics query -w "$LA_ID" \
            --analytics-query "$1" -o json 2>>"$WORK/errors.txt"); then
        printf '%s' "${out:-[]}"
    else
        echo '[]'
        return 1
    fi
}

la_search() {  # la_search KQL [TIMESPAN] -> JSON array of rows, for Basic-plan tables (e.g. ContainerLogV2)
    local out
    if [[ -n $LA_ID ]] && out=$(timeout "$AZ_TIMEOUT" az rest --method post --resource https://api.loganalytics.io \
            --url "https://api.loganalytics.io/v1/workspaces/$LA_ID/search?timespan=${2:-PT15M}" \
            --body "$(jq -cn --arg q "$1" '{query: $q}')" -o json 2>>"$WORK/errors.txt"); then
        jq -c '.tables[0] as $t | [ $t.rows[] as $r | [range(0; $t.columns | length)]
               | map({key: $t.columns[.].name, value: ($r[.] | tostring)}) | from_entries ]' <<<"$out" 2>/dev/null || echo '[]'
    else
        echo '[]'
        return 1
    fi
}

##############################################################################
# PLATFORM HEALTH
##############################################################################

# AKS control plane
if [[ $AKS_JSON == '{}' ]]; then
    record platform "AKS Cluster" "UNKNOWN" "az aks show failed - check the service principal has Reader on $AKS_RG"
else
    read -r A_PROV A_POWER A_VER A_TIER A_PLAN A_CHAN A_OSCHAN <<<"$(jq -r '[
        .provisioningState // "?", .powerState.code // "?", .currentKubernetesVersion // .kubernetesVersion // "?",
        .sku.tier // "?", .supportPlan // "KubernetesOfficial",
        .autoUpgradeProfile.upgradeChannel // "none", .autoUpgradeProfile.nodeOsUpgradeChannel // "none"
        ] | @tsv' <<<"$AKS_JSON")"
    if [[ $A_POWER != Running ]]; then A_ST=FAILED
    elif [[ $A_PROV == Succeeded ]]; then A_ST=HEALTHY
    elif [[ $A_PROV =~ ^(Updating|Upgrading|Scaling|Creating)$ ]]; then A_ST=DEGRADED
    else A_ST=FAILED; fi
    record platform "AKS Cluster" "$A_ST" "$A_PROV / $A_POWER · v$A_VER · $A_TIER tier · auto-upgrade: $A_CHAN, node OS: $A_OSCHAN"
fi

# Node pools: state + node image currency
POOL_ROWS=""
POOL_ST=HEALTHY
while IFS=$'\t' read -r p_name p_mode p_count p_prov p_power p_img p_ver p_vm p_scale <&3; do
    [[ -z $p_name ]] && continue
    latest=$(azs aks nodepool get-upgrades -g "$AKS_RG" --cluster-name "$AKS_NAME" --nodepool-name "$p_name" \
             | jq -r '.latestNodeImageVersion // empty')
    img_note="current"
    [[ -n $latest && $latest != "$p_img" ]] && img_note="update available: $latest"
    [[ -z $latest ]] && img_note="?"
    if [[ $p_power != Running || $p_prov == Failed ]]; then ps=FAILED
    elif [[ $p_prov != Succeeded ]]; then ps=DEGRADED
    else ps=HEALTHY; fi
    POOL_ST=$(worst "$POOL_ST" "$ps")
    POOL_ROWS+=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' "$p_name" "$p_mode" "$p_count" "$p_scale" "$p_vm" "v$p_ver" "$p_img" "$img_note" "$p_prov/$p_power")$'\n'
done 3< <(jq -r '.agentPoolProfiles[]? | [ .name, .mode, .count,
            .provisioningState // "?", .powerState.code // "?", .nodeImageVersion // "?",
            .currentOrchestratorVersion // .orchestratorVersion // "?", .vmSize,
            (if .enableAutoScaling then "auto \(.minCount)-\(.maxCount)" else "fixed" end) ] | @tsv' <<<"$AKS_JSON")
POOL_ROWS=${POOL_ROWS%$'\n'}
N_POOLS=$(count "$POOL_ROWS")
if (( N_POOLS == 0 )); then
    record platform "Node Pools" "UNKNOWN" "no node pool data"
else
    N_IMG=$(grep -c 'update available' <<<"$POOL_ROWS")
    record platform "Node Pools" "$POOL_ST" "$N_POOLS pool(s)$( (( N_IMG > 0 )) && echo " · $N_IMG with a newer node image")"
fi

# Kubernetes version support (AKS's own calendar, from az aks get-versions)
VERS_JSON=$(azs aks get-versions -l "$AKS_LOCATION") || VERS_JSON='{}'
K8S_MINOR=$(sed -E 's/^v?([0-9]+\.[0-9]+).*/\1/' <<<"${A_VER:-?}")
read -r V_STATE V_DETAIL <<<"$(jq -r --arg m "$K8S_MINOR" --arg cur "${A_VER:-}" --arg plan "${A_PLAN:-KubernetesOfficial}" '
    def semver: split(".") | map(tonumber? // 0);
    (.values // []) | map(select(.isPreview != true)) as $all
    | ($all | map(select((.capabilities.supportPlan // ["KubernetesOfficial"]) | index("KubernetesOfficial"))) | map(.version) | sort_by(semver)) as $official
    | ($all | map(select(.version == $m)) | .[0]) as $mine
    | ((($mine.patchVersions // {}) | keys | sort_by(semver) | last) // "") as $lp
    | (if ($all | length) == 0 then ["UNKNOWN", "could not read supported AKS versions"]
       elif ($official | index($m)) == null then
            (if $mine != null and $plan == "AKSLongTermSupport" then ["HEALTHY", "v\($cur) on AKS Long Term Support"]
             else ["FAILED", "v\($cur) is no longer a supported AKS version - upgrade now (supported: \($official | join(", ")))"] end)
       elif $m == $official[0] then ["DEGRADED", "v\($cur) is the oldest supported AKS version - plan upgrade to \($official | last)"]
       else ["HEALTHY", "v\($cur) supported (AKS supports \($official | join(", ")))"] end) as $r
    | "\($r[0]) \($r[1])\(if $lp != "" and $lp != $cur then " · latest patch v\($lp)" else "" end)"' <<<"$VERS_JSON" 2>/dev/null)"
if [[ -n ${K8S_UPGRADE_PLANNED:-} && ${V_STATE:-} =~ ^(DEGRADED|FAILED)$ ]] && ! [[ $(date +%F) > ${K8S_UPGRADE_PLANNED_UNTIL:-9999-12-31} ]]; then
    V_DETAIL="$K8S_UPGRADE_PLANNED · ${V_DETAIL}"; V_STATE=PLANNED
fi
record platform "K8s Version" "${V_STATE:-UNKNOWN}" "${V_DETAIL:-could not determine}"

# Nodes
TOTAL_NODES=$(jq '.items | length' "$WORK/nodes.json")
READY_NODES=$(jq '[.items[] | select(any(.status.conditions[]?; .type=="Ready" and .status=="True"))] | length' "$WORK/nodes.json")
CORDONED=$(jq -r '[.items[] | select(.spec.unschedulable==true) | .metadata.name] | join(", ")' "$WORK/nodes.json")
NODE_PRESSURE=$(jq -r '.items[] | .metadata.name as $n | .status.conditions[]?
    | select((.type | test("Pressure|NetworkUnavailable")) and .status=="True")
    | "\($n)\t\(.type)"' "$WORK/nodes.json")
NODE_LIST=$(jq -r "$JQ_AGE"'now as $now | .items[] | [
      .metadata.name,
      (.metadata.labels.agentpool // .metadata.labels["kubernetes.azure.com/agentpool"] // "-"),
      ((if any(.status.conditions[]?; .type=="Ready" and .status=="True") then "Ready" else "NotReady" end)
        + (if .spec.unschedulable then ",SchedulingDisabled" else "" end)),
      .status.nodeInfo.kubeletVersion,
      (($now - (.metadata.creationTimestamp | fromdateiso8601)) | hage)
    ] | @tsv' "$WORK/nodes.json")
NODES_NEW=$(jq '[now as $now | .items[] | select(($now - (.metadata.creationTimestamp | fromdateiso8601)) < 86400)] | length' "$WORK/nodes.json")

if (( TOTAL_NODES == 0 )); then NODE_STATUS=FAILED
elif (( READY_NODES == TOTAL_NODES )) && [[ -z "$NODE_PRESSURE" ]]; then NODE_STATUS=HEALTHY
else NODE_STATUS=DEGRADED; fi
NODE_DETAIL="$READY_NODES/$TOTAL_NODES Ready${CORDONED:+ · cordoned: $CORDONED}"
(( NODES_NEW > 0 )) && NODE_DETAIL+=" · $NODES_NEW replaced in last 24h (upgrade?) - check RabbitMQ consumers below"
record platform "Nodes" "$NODE_STATUS" "$NODE_DETAIL"

# Node CPU / memory (metrics-server) + disk (kubelet stats, free - InsightsMetrics no longer collected)
DISK_JSON=$(for n in $(k get nodes -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
        k get --raw "/api/v1/nodes/$n/proxy/stats/summary" 2>/dev/null \
          | jq -c --arg n "$n" '.node.fs | select((.capacityBytes // 0) > 0) | {Computer: $n, Pct: (100 * .usedBytes / .capacityBytes), Path: "/"}'
    done | jq -sc '.')
NODE_RES=$(jq -rn --arg top "$TOP_NODES" --argjson d "$DISK_JSON" \
    --argjson cw "$NODE_CPU_WARN" --argjson cc "$NODE_CPU_CRIT" --argjson mw "$NODE_MEM_WARN" \
    --argjson mc "$NODE_MEM_CRIT" --argjson dw "$NODE_DISK_WARN" --argjson dc "$NODE_DISK_CRIT" '
    ($d | map({key: (.Computer | ascii_downcase), value: {pct: (.Pct | tostring | tonumber? // 0), path: .Path}}) | from_entries) as $disk
    | $top | split("\n") | .[1:][] | select(length > 0) | [splits(" +")] as $f
    | ($f[2] | rtrimstr("%") | tonumber? // 0) as $cpu | ($f[4] | rtrimstr("%") | tonumber? // 0) as $mem
    | ($disk[$f[0] | ascii_downcase]) as $dk
    | [ $f[0], "\($cpu)%", "\($mem)%",
        (if $dk then "\($dk.pct | floor)% (\($dk.path))" else "n/a" end),
        (if $cpu >= $cc or $mem >= $mc or (($dk.pct // 0) >= $dc) then "CRITICAL"
         elif $cpu >= $cw or $mem >= $mw or (($dk.pct // 0) >= $dw) then "WARNING" else "OK" end) ] | @tsv' 2>/dev/null)
if [[ -z $NODE_RES ]]; then
    record platform "Node Resources" "UNKNOWN" "metrics-server data unavailable"
else
    N_CRIT=$(awk -F'\t' '$5=="CRITICAL"' <<<"$NODE_RES" | wc -l)
    N_WARN=$(awk -F'\t' '$5=="WARNING"'  <<<"$NODE_RES" | wc -l)
    HOT=$(awk -F'\t' '$5!="OK" {printf "%s%s (cpu %s, mem %s, disk %s)", sep, $1, $2, $3, $4; sep=", "}' <<<"$NODE_RES")
    if   (( N_CRIT > 0 )); then NR_ST=FAILED
    elif (( N_WARN > 0 )); then NR_ST=DEGRADED
    else NR_ST=HEALTHY; fi
    record platform "Node Resources" "$NR_ST" "${HOT:-all $(count "$NODE_RES") nodes below cpu ${NODE_CPU_WARN}% / mem ${NODE_MEM_WARN}% / disk ${NODE_DISK_WARN}%}"
fi

# Deployments (scaled-to-zero ignored)
DEPLOYMENT_ISSUES=$(jq -r '.items[] | (.spec.replicas // 1) as $want | select($want > 0)
    | select((.status.readyReplicas // 0) < $want or (.status.availableReplicas // 0) < $want)
    | ["\(.metadata.namespace)/\(.metadata.name)",
       "\(.status.readyReplicas // 0)/\($want)",
       (.status.availableReplicas // 0),
       (.status.updatedReplicas // 0)] | @tsv' "$WORK/deploy.json")
N=$(count "$DEPLOYMENT_ISSUES")
record platform "Deployments" "$( (( N == 0 )) && echo HEALTHY || echo DEGRADED)" "$( (( N > 0 )) && echo "$N unhealthy")"

# DaemonSets
DAEMONSET_ISSUES=$(jq -r '.items[] | (.status.desiredNumberScheduled // 0) as $want
    | select((.status.numberReady // 0) < $want or (.status.numberUnavailable // 0) > 0)
    | ["\(.metadata.namespace)/\(.metadata.name)",
       "\(.status.numberReady // 0)/\($want)",
       (.status.numberUnavailable // 0)] | @tsv' "$WORK/ds.json")
N=$(count "$DAEMONSET_ISSUES")
record platform "DaemonSets" "$( (( N == 0 )) && echo HEALTHY || echo DEGRADED)" "$( (( N > 0 )) && echo "$N unhealthy")"

# StatefulSets
STATEFULSET_ISSUES=$(jq -r '.items[] | (.spec.replicas // 1) as $want | select($want > 0)
    | select((.status.readyReplicas // 0) < $want)
    | ["\(.metadata.namespace)/\(.metadata.name)", "\(.status.readyReplicas // 0)/\($want)"] | @tsv' "$WORK/sts.json")
N=$(count "$STATEFULSET_ISSUES")
record platform "StatefulSets" "$( (( N == 0 )) && echo HEALTHY || echo DEGRADED)" "$( (( N > 0 )) && echo "$N unhealthy")"

# Busy-looping pods: CPU near a full core (gaia-hfpackager pattern)
BUSY_PODS=$(awk -v t="$BUSY_POD_MILLICORES" '
    { c = $3; if (c ~ /m$/) { sub(/m$/, "", c); c += 0 } else { c = c * 1000 }
      if (c >= t) printf "%s\t%s\t%sm\t%s\n", $1, $2, c, $4 }' <<<"$TOP_PODS_ALL")
N_BUSY=$(count "$BUSY_PODS")
if [[ -z $TOP_PODS_ALL ]]; then record platform "Busy Pods" "UNKNOWN" "metrics-server data unavailable"
elif (( N_BUSY == 0 )); then record platform "Busy Pods" "HEALTHY" "no pod using ${BUSY_POD_MILLICORES}m+ CPU"
else record platform "Busy Pods" "DEGRADED" "$N_BUSY pod(s) using ${BUSY_POD_MILLICORES}m+ CPU - possible busy loop, check their logs"; fi

##############################################################################
# LOG ANALYTICS (cost driver)
##############################################################################

LA_DAILY_JSON=$(la_query 'Usage
| where TimeGenerated > startofday(ago(15d)) and IsBillable
| summarize GB = round(sum(Quantity) / 1024, 2) by Day = startofday(TimeGenerated)
| order by Day asc')
LA_OK=$?
LA_TABLES_JSON=$(la_query 'Usage
| where TimeGenerated > ago(24h) and IsBillable
| summarize GB = round(sum(Quantity) / 1024, 2) by DataType
| top 8 by GB')
LA_TABLES=$(jq -r '.[] | [.DataType, "\(.GB) GB"] | @tsv' <<<"$LA_TABLES_JSON" 2>/dev/null)

TODAY=$(date -u +%F); YDAY=$(date -u -d yesterday +%F)
HOURS_TODAY=$(( $(date -u +%-H) + 1 ))
read -r Y_GB T_GB BASE_GB <<<"$(jq -r --arg t "$TODAY" --arg y "$YDAY" '
    map({d: (.Day[0:10]), gb: (.GB | tostring | tonumber? // 0)}) as $r
    | ($r | map(select(.d != $t and .d != $y)) | map(.gb) | sort) as $prev
    | [ ($r | map(select(.d == $y)) | .[0].gb // 0),
        ($r | map(select(.d == $t)) | .[0].gb // 0),
        (if ($prev | length) > 0 then $prev[($prev | length / 4 | floor)] else 0 end) ] | @tsv' <<<"$LA_DAILY_JSON" 2>/dev/null)"
LA_DAILY_ROWS=$(jq -r '.[-8:][] | [(.Day[0:10]), "\(.GB) GB"] | @tsv' <<<"$LA_DAILY_JSON" 2>/dev/null)

if (( LA_OK != 0 )) || [[ -z $LA_DAILY_ROWS ]]; then
    record platform "Log Ingestion" "UNKNOWN" "could not query workspace $LA_WORKSPACE"
else
    read -r LA_ST LA_DETAIL <<<"$(awk -v y="$Y_GB" -v t="$T_GB" -v b="$BASE_GB" -v h="$HOURS_TODAY" \
        -v w="$LA_DAILY_WARN_GB" -v c="$LA_DAILY_CRIT_GB" -v f="$LA_SPIKE_FACTOR" -v p="$LA_PRICE_PER_GB" 'BEGIN {
        proj = t / h * 24
        st = "HEALTHY"
        if (y >= c || proj >= c) st = "FAILED"
        else if (y >= w || proj >= w || (b > 0 && y >= b * f && y >= 1)) st = "DEGRADED"
        printf "%s yesterday %.1f GB (~£%.0f), today so far %.1f GB (~%.0f GB projected), normal %.1f GB/day", st, y, y * p, t, proj, b
        if (st != "HEALTHY") printf " - see Top Log Producers"
    }')"
    # logcap-patch: the workspace stops accepting data once the daily cap is reached
    LA_INGEST=$(jq -r '.workspaceCapping.dataIngestionStatus // "?"' <<<"$LA_WS_JSON")
    LA_RESET=$(jq -r '(.workspaceCapping.quotaNextResetTime // "") | .[11:16]' <<<"$LA_WS_JSON")
    LA_CAPGB=$(jq -r '.workspaceCapping.dailyQuotaGb // "?"' <<<"$LA_WS_JSON")
    if [[ $LA_INGEST == OverQuota ]]; then
        LA_ST=FAILED
        LA_DETAIL="OVER DAILY CAP (${LA_CAPGB} GB) - new logs are being dropped until ${LA_RESET:-reset} UTC · $LA_DETAIL"
    fi
    record platform "Log Ingestion" "$LA_ST" "$LA_DETAIL"
fi

# Log floods: lines per pod in the last 15 minutes (ContainerLogV2, Basic plan -> search API)
LOG_RAW=$(la_search 'ContainerLogV2
| summarize Lines = count() by Namespace = PodNamespace, PodName
| top 10 by Lines' PT15M); LOG_RC=$?   # logcap-patch
LOG_TOP=$(jq -r --argjson t "$LOG_FLOOD_LINES_15M" '.[]
    | (.Lines | tostring | tonumber? // 0) as $l
    | [(.Namespace // "?"), (.PodName // "?"), $l, (if $l >= $t then "FLOOD" else "OK" end)] | @tsv' <<<"$LOG_RAW" 2>/dev/null)
LOG_FLOODS=$(awk -F'\t' '$4=="FLOOD"' <<<"$LOG_TOP")
N_FLOOD=$(count "$LOG_FLOODS")
if [[ -z $LOG_TOP && ${LA_INGEST:-} == OverQuota ]]; then record platform "Log Floods" "UNKNOWN" "not checked - workspace is over its ${LA_CAPGB:-?} GB daily cap, container logs dropped until ${LA_RESET:-reset} UTC (see Log Ingestion)"
elif [[ -z $LOG_TOP ]] && (( LOG_RC != 0 )); then record platform "Log Floods" "UNKNOWN" "log search query failed - see errors.txt"
elif [[ -z $LOG_TOP ]]; then record platform "Log Floods" "UNKNOWN" "no container log rows in the last 15 min although the workspace is accepting data - check the ama-logs pods"
elif (( N_FLOOD == 0 )); then record platform "Log Floods" "HEALTHY" "busiest pod $(head -1 <<<"$LOG_TOP" | cut -f2,3 | tr '\t' ' ') lines/15m"
else record platform "Log Floods" "FAILED" "$N_FLOOD pod(s) over $LOG_FLOOD_LINES_15M lines/15m: $(cut -f2 <<<"$LOG_FLOODS" | paste -sd, -)"; fi

# Log Analytics settings (information only - never counts as a problem)
if [[ $LA_WS_JSON == '{}' ]]; then
    record platform "Log Settings" "UNKNOWN" "could not read workspace $LA_WORKSPACE"
else
    read -r LA_SKU LA_RET LA_CAP <<<"$(jq -r '[.sku.name // "?", .retentionInDays // "?", .workspaceCapping.dailyQuotaGb // -1] | @tsv' <<<"$LA_WS_JSON")"
    LEGACY_GB=$(jq -r '[.[] | select(.DataType == "ContainerLog") | .GB | tostring | tonumber? // 0] | add // 0' <<<"$LA_TABLES_JSON" 2>/dev/null)
    LS_DETAIL="plan $LA_SKU · retention ${LA_RET}d · daily cap: $(awk -v c="$LA_CAP" 'BEGIN { if (c < 0) print "none"; else print c " GB" }')"
    awk -v g="${LEGACY_GB:-0}" 'BEGIN { exit !(g > 0) }' && \
        LS_DETAIL+=" · ${LEGACY_GB} GB/24h in legacy ContainerLog table - ContainerLogV2 with Basic logs would cut this"
    record platform "Log Settings" "INFO" "$LS_DETAIL"
fi

##############################################################################
# POD ISSUES (looks at real container state, not grep on text output)
##############################################################################

jq -r --argjson grace "$POD_GRACE_SECONDS" "$JQ_AGE"'
  now as $now
  | .items[]
  | select(.status.phase != "Succeeded")
  | (.status.containerStatuses // []) as $cs
  | ([(.status.initContainerStatuses // [])[], $cs[]] | map(.state.waiting.reason // empty) | first) as $waiting
  | (if .metadata.deletionTimestamp then "Terminating"
     elif .status.reason then .status.reason
     elif $waiting then $waiting
     elif .status.phase == "Failed" then "Failed"
     elif .status.phase == "Pending" then "Pending"
     elif ($cs | length) == 0 or ($cs | any(.ready | not)) then "NotReady"
     else empty end) as $reason
  | ((.metadata.deletionTimestamp // .metadata.creationTimestamp) | fromdateiso8601) as $since
  | select(($reason | IN("Pending","ContainerCreating","PodInitializing","NotReady","Terminating") | not)
           or ($now - $since) > $grace)
  | [ .metadata.namespace, .metadata.name, $reason,
      "\([$cs[] | select(.ready)] | length)/\($cs | length)",
      ([$cs[].restartCount] | add // 0),
      (($now - (.metadata.creationTimestamp | fromdateiso8601)) | hage),
      ((.metadata.ownerReferences // []) | map(select(.kind == "Job")) | .[0].name // "") ] | @tsv
' "$WORK/pods.json" > "$WORK/pod-issues-raw.tsv"

KNOWN_RE=""
for kre in "${KNOWN_ISSUE_PODS[@]}"; do KNOWN_RE+="${KNOWN_RE:+|}$kre"; done
awk -F'\t' -v re="$KNOWN_RE" -v kf="$WORK/known-issues.tsv" -v af="$WORK/pod-issues-active.tsv" '
    BEGIN { OFS="\t"; printf "" > kf; printf "" > af }
    { if (re != "" && ($1 "/" $2) ~ ("^(" re ")$")) print > kf; else print > af }' "$WORK/pod-issues-raw.tsv"

awk -F'\t' 'BEGIN { OFS="\t" }
    $7 != "" && $3 ~ /^(Failed|Error|DeadlineExceeded|BackoffLimitExceeded)$/ {
        key = $1 SUBSEP $7; n[key]++
        if (!(key in age)) { age[key] = $6; ns[key] = $1; job[key] = $7; order[++o] = key }
        next }
    { print $1, $2, $3, $4, $5, $6 }
    END { for (i = 1; i <= o; i++) { kk = order[i]
            print ns[kk], "job/" job[kk] " (" n[kk] " failed pod" (n[kk] > 1 ? "s" : "") ")", "JobFailed", "-", "-", age[kk] } }
' "$WORK/pod-issues-active.tsv" > "$WORK/pod-issues.tsv"

FAILED=$(wc -l < "$WORK/pod-issues.tsv")
ACTIVE_ISSUES=$(cat "$WORK/pod-issues.tsv")
KNOWN_ISSUES=$(cut -f1-6 "$WORK/known-issues.tsv")
N_KNOWN=$(count "$KNOWN_ISSUES")

awk -F'\t' '{ n = $2; sub(/ \(.*$/, "", n); print $1 "/" n }' "$WORK/pod-issues.tsv" | sort -u > "$CURRENT_FAILED"
NEW_ISSUES=$(comm -13 "$PREVIOUS_FAILED" "$CURRENT_FAILED")
RESOLVED_ISSUES=$(comm -23 "$PREVIOUS_FAILED" "$CURRENT_FAILED")

RECENT_RESTARTS=$(jq -r '
  now as $now | .items[] | . as $p | .status.containerStatuses[]?
  | select(.lastState.terminated.finishedAt != null)
  | select(($now - (.lastState.terminated.finishedAt | fromdateiso8601)) < 86400)
  | ["\($p.metadata.namespace)/\($p.metadata.name)", .name,
     (.lastState.terminated.reason // "?"), .lastState.terminated.exitCode, .restartCount] | @tsv' "$WORK/pods.json")

##############################################################################
# CRITICAL SERVICES
##############################################################################

# Pod health for a namespace (optionally filtered by pod-name regex)
ns_pod_status() {
    local ns=$1 re=${2:-.} total issues
    total=$(jq --arg ns "$ns" --arg re "$re" \
        '[.items[] | select(.metadata.namespace==$ns and (.metadata.name | test($re)))] | length' "$WORK/pods.json")
    issues=$(awk -F'\t' -v ns="$ns" -v re="$re" '$1==ns && $2 ~ re' "$WORK/pod-issues.tsv" | wc -l)
    if   (( total == 0 ));      then echo MISSING
    elif (( issues == 0 ));     then echo HEALTHY
    elif (( issues < total ));  then echo DEGRADED
    else                             echo FAILED
    fi
}

workload_status() {  # file ns name
    jq -r --arg ns "$2" --arg n "$3" '
      [.items[] | select(.metadata.namespace==$ns and .metadata.name==$n)]
      | if length == 0 then "MISSING"
        else .[0] | (.spec.replicas // 1) as $want | (.status.readyReplicas // 0) as $ready
          | if $want == 0 then "DISABLED"
            elif $ready >= $want then "HEALTHY"
            elif $ready > 0 then "DEGRADED"
            else "FAILED" end
        end' "$WORK/$1.json"
}

workload_ready() {  # file ns name -> "ready/desired ready"
    jq -r --arg ns "$2" --arg n "$3" '.items[] | select(.metadata.namespace==$ns and .metadata.name==$n)
        | "\(.status.readyReplicas // 0)/\(.spec.replicas // 1) ready"' "$WORK/$1.json"
}

# RabbitMQ: broker workload, broker alarms, and every queue vs the app that should consume it.
# Catches the 14 Oct 2026 failures: apps that silently lose their consumer after RabbitMQ
# restarts (0 consumers, or 1 of 2), and queues stalled on a poison message.
QUEUE_ISSUES=""
RABBIT_PODS=""
PREV_QUEUES='{}'
[[ -s $QUEUE_STATE ]] && PREV_QUEUES=$(cat "$QUEUE_STATE")
NEW_QUEUE_STATE='{}'
QUEUES_CHECKED=false

for rns in "${RABBIT_NAMESPACES[@]}"; do
    rname=$(jq -r --arg ns "$rns" --arg re "$RABBIT_NAME_REGEX" \
        '[.items[] | select(.metadata.namespace==$ns and (.metadata.name | test($re)))][0].metadata.name // empty' "$WORK/sts.json")
    if [[ -z $rname ]]; then
        record service "RabbitMQ ($rns)" "MISSING" "no StatefulSet matching '$RABBIT_NAME_REGEX'"
        continue
    fi
    rstat=$(workload_status sts "$rns" "$rname")
    rdetail="$rname $(workload_ready sts "$rns" "$rname")"

    RABBIT_PODS+=$(jq -r --arg ns "$rns" --arg re "$RABBIT_NAME_REGEX" '.items[]
        | select(.metadata.namespace==$ns and (.metadata.name | test($re)))
        | [.metadata.namespace, .metadata.name, .status.phase,
           "\([.status.containerStatuses[]? | select(.ready)] | length)/\(.status.containerStatuses // [] | length)",
           ([.status.containerStatuses[]?.restartCount] | add // 0)] | @tsv' "$WORK/pods.json")$'\n'

    rpod=$(jq -r --arg ns "$rns" --arg re "$RABBIT_NAME_REGEX" \
        '[.items[] | select(.metadata.namespace==$ns and (.metadata.name | test($re)) and .status.phase=="Running")][0].metadata.name // empty' "$WORK/pods.json")
    if [[ -z $rpod ]]; then
        record service "RabbitMQ ($rns)" "FAILED" "$rdetail · no running broker pod"
        continue
    fi

    # Broker alarms (memory / disk) block every publisher
    if ! alarm_out=$(k exec -n "$rns" "$rpod" -c "$RABBIT_CONTAINER" -- rabbitmq-diagnostics -q check_alarms 2>&1 </dev/null); then
        if grep -qiE 'forbidden|cannot exec' <<<"$alarm_out"; then
            rstat=$(worst "$rstat" UNKNOWN); rdetail+=" · no permission for pods/exec"
        else
            rstat=FAILED; rdetail+=" · ALARM: $(tr -s '\n' ' ' <<<"$alarm_out" | cut -c1-120)"
        fi
    fi
    record service "RabbitMQ ($rns)" "$rstat" "$rdetail"

    # Queues
    if ! k exec -n "$rns" "$rpod" -c "$RABBIT_CONTAINER" -- rabbitmqctl list_queues -q --formatter json \
            name messages_ready messages_unacknowledged consumers > "$WORK/queues-$rns.json" 2>>"$WORK/errors.txt" </dev/null \
       || ! jq -e 'type=="array"' "$WORK/queues-$rns.json" >/dev/null 2>&1; then
        record service "RabbitMQ Queues ($rns)" "UNKNOWN" "could not list queues via $rpod"
        continue
    fi
    QUEUES_CHECKED=true

    # Previous run is used to tell apart:
    #   - an app that lost its RabbitMQ connection (restart fixes it), and
    #   - an app that got stuck on a message it can't process and then lost its consumer
    #     (restarting just repeats the crash - the app needs fixing)
    rows=$(jq -r --slurpfile d "$WORK/deploy.json" --slurpfile cj "$WORK/cron.json" --arg ns "$rns" --arg ign "$QUEUE_IGNORE_REGEX" \
                 --argjson backlog "$QUEUE_BACKLOG_WARN" --argjson growth "$QUEUE_GROWTH_WARN" --argjson limits "$QUEUE_LIMITS" --argjson prev "$PREV_QUEUES" '
        ($d[0].items | map(select(.metadata.namespace == $ns and (.spec.replicas // 1) > 0))
                     | map({key: .metadata.name, value: (.status.readyReplicas // 0)}) | from_entries) as $apps
        | ($cj[0].items | map(select(.metadata.namespace == $ns))
                        | map({key: .metadata.name, value: (.spec.suspend == true)}) | from_entries) as $cronmap
        | ($cronmap | keys) as $crons
        | .[] | select($ign == "" or (.name | test($ign) | not))
        | (.messages_ready // 0) as $r | (.messages_unacknowledged // 0) as $u | (.consumers // 0) as $c
        | .name as $q
        | $apps[$q] as $pods
        | ([$crons[] | select(. == $q or startswith($q + "-"))] | first) as $cron
        | (if $cron != null and $cronmap[$cron] then " (it is SUSPENDED)" else "" end) as $susp
        | $prev["\($ns)/\($q)"] as $last
        | $limits["\($ns)/\($q)"] as $lim
        | (if $lim != null then 1e18 else $growth end) as $gth
        | (if $lim != null then $lim else $backlog end) as $bl
        | (if $last != null then $r - ($last.r // 0) else 0 end) as $grew
        | (if $last != null and $grew >= $gth then " (up \($grew) since last run)" else "" end) as $gnote
        | (if $pods == null then
              (if $cron != null then
                  (if $grew >= $gth and $last != null then ["DEGRADED", "backlog growing\($gnote) - processed by CronJob \($cron)\($susp), check it runs"]
                   elif $lim != null and $r > $lim then ["DEGRADED", "\($r) messages waiting - above the agreed limit of \($lim) for this batch queue; check CronJob \($cron)\($susp) ran"]
                   elif $susp != "" and $r > 0 then ["DEGRADED", "\($r) messages waiting - CronJob \($cron) that processes them is SUSPENDED"]
                   else ["OK", ""] end)
               elif $r > 0 then ["DEGRADED", "\($r) messages waiting but no deployment or CronJob called \($q) - nothing is processing them\($gnote)"]
               else ["OK", ""] end)
           elif $pods == 0 then
              (if $r > 0 then ["FAILED", "deployment has 0 ready pods"] else ["OK", ""] end)
           elif $c == 0 and $last != null and ($last.p == true or ($last.u // 0) > 0 or (($last.c // 0) > 0 and $r > 0 and $r >= ($last.r // 0))) then
              ["FAILED", "consumers dropped while messages were stuck - app is crashing on a message. Restarting will NOT fix it - needs an app fix (see last error)"]
           elif $c == 0 then
              ["FAILED", "no consumers although \($pods) pod(s) running - check last error, then kubectl rollout restart deployment/\($q) -n \($ns)"]
           elif $last != null and $u > 0 and $r > 0 and $last.r == $r and $last.u == $u then
              ["FAILED", "stalled since last run (\($u) unacked, \($r) waiting) - app is stuck on a message, needs an app fix (see last error)"]
           elif $c < $pods then
              ["DEGRADED", "only \($c) of \($pods) pods consuming - kubectl rollout restart deployment/\($q) -n \($ns)"]
           elif $last != null and $grew >= $gth then
              ["DEGRADED", "backlog growing\($gnote) - consumers not keeping up"]
           elif $r >= $bl then
              ["DEGRADED", "backlog of \($r) messages\(if $lim != null then " (above limit \($lim))" else "" end)"]
           else ["OK", ""] end) as $s
        | [$q, $r, $u, $c, ($pods // "-"), $s[0], $s[1]] | @tsv' "$WORK/queues-$rns.json")

    # p = "app is stuck on a message" - remembered until the queue is healthy again
    POISONED=$(awk -F'\t' '$7 ~ /app fix/ { print $1 }' <<<"$rows" | jq -R . | jq -sc .)
    NEW_QUEUE_STATE=$(jq -c --arg ns "$rns" --argjson acc "$NEW_QUEUE_STATE" --argjson pz "$POISONED" \
        '$acc + (map({key: "\($ns)/\(.name)", value: {r: (.messages_ready // 0), u: (.messages_unacknowledged // 0),
                     c: (.consumers // 0), p: (.name as $n | $pz | index($n) != null)}}) | from_entries)' \
        "$WORK/queues-$rns.json")

    # For each problem queue with an app behind it, add the app's latest error line
    bad=""
    while IFS=$'\t' read -r q_name q_r q_u q_c q_pods q_st q_note; do
        [[ -z $q_name || $q_st == OK ]] && continue
        q_err="-"
        if [[ $q_pods != "-" ]]; then
            q_err=$(k logs -n "$rns" "deployment/$q_name" --tail=500 2>/dev/null </dev/null \
                    | grep -E 'Exception|Traceback|\[ERR\]| ERR\]|ERROR|Error:' | tail -1 | tr -s ' \t' ' ' | cut -c1-150)
            [[ -z $q_err ]] && q_err="-"
        fi
        bad+=$(printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s' "$q_name" "$q_r" "$q_u" "$q_c" "$q_pods" "$q_st" "$q_note" "$q_err")$'\n'
    done <<<"$rows"
    bad=${bad%$'\n'}
    total_q=$(count "$rows")
    n_fail=$(awk -F'\t' '$6=="FAILED"' <<<"$rows" | wc -l)
    n_deg=$(awk -F'\t' '$6=="DEGRADED"' <<<"$rows" | wc -l)
    [[ -n $bad ]] && QUEUE_ISSUES+=$(awk -F'\t' -v ns="$rns" 'BEGIN{OFS="\t"} {print ns, $0}' <<<"$bad")$'\n'
    if   (( n_fail > 0 )); then qst=FAILED
    elif (( n_deg > 0 ));  then qst=DEGRADED
    else qst=HEALTHY; fi
    record service "RabbitMQ Queues ($rns)" "$qst" "$total_q queues · $n_fail failed, $n_deg warning"
done
QUEUE_ISSUES=${QUEUE_ISSUES%$'\n'}
RABBIT_PODS=${RABBIT_PODS%$'\n'}

# Ingress controllers (whichever namespaces exist)
ING_FOUND=false
for ins in "${INGRESS_NAMESPACES[@]}"; do
    if [[ $(ns_pod_status "$ins") != MISSING ]]; then
        ING_FOUND=true
        record service "Ingress ($ins)" "$(ns_pod_status "$ins")"
    fi
done
$ING_FOUND || record service "Ingress" "MISSING" "no pods in ${INGRESS_NAMESPACES[*]}"

# cert-manager, plus renewals stuck on ACME challenges (leftover acmesolver pods)
STUCK_CHALLENGES=$(jq -r --argjson s "$ACME_STUCK_SECONDS" "$JQ_AGE"'now as $now | .items[]
    | select((.status.state // "pending") != "valid")
    | select(($now - (.metadata.creationTimestamp | fromdateiso8601)) > $s)
    | [ "\(.metadata.namespace)/\(.spec.dnsName // .metadata.name)", (.status.state // "pending"),
        (($now - (.metadata.creationTimestamp | fromdateiso8601)) | hage),
        ((.status.reason // "") | gsub("[\n\t]"; " ") | .[0:110]) ] | @tsv' "$WORK/challenges.json" 2>/dev/null)
SOLVER_PODS=$(jq -r --argjson s "$ACME_STUCK_SECONDS" 'now as $now | [.items[]
    | select(any(.spec.containers[]?; .image | test("acmesolver")))
    | select(($now - (.metadata.creationTimestamp | fromdateiso8601)) > $s)] | length' "$WORK/pods.json")
CM=$(ns_pod_status cert-manager)
CM_DETAIL=""
N_CHAL=$(count "$STUCK_CHALLENGES")
if (( N_CHAL > 0 || SOLVER_PODS > 0 )); then
    CM=$(worst "$CM" DEGRADED)
    CM_DETAIL="$N_CHAL ACME challenge(s) stuck, $SOLVER_PODS solver pod(s) older than $((ACME_STUCK_SECONDS / 60))m"
fi
record service "Cert Manager" "$CM" "$CM_DETAIL"

# Azure-managed agents
record service "Container Insights" "$(ns_pod_status kube-system '^ama-logs')" "log collection agent (ama-logs)"
CSI=$(ns_pod_status kube-system '^csi-')
record service "Storage (CSI)" "$CSI"
BK_AGENT=$(ns_pod_status dataprotection-microsoft)
[[ $BK_AGENT == MISSING ]] && BK_AGENT=DISABLED

# AKS Backup: newest snapshot age + failed backup jobs (last 48h)
SNAP_JSON=$(azs snapshot list -g "$BACKUP_RG" --query "[?starts_with(name,'$BACKUP_SNAPSHOT_PREFIX')].{name:name,created:timeCreated,size:diskSizeGB}") || SNAP_JSON='[]'
read -r SNAP_N SNAP_AGE SNAP_GB <<<"$(jq -r "$JQ_TS"'
    [length, (if length > 0 then ((now - (map(.created | azts) | max)) / 3600 | floor) else -1 end),
     (map(.size // 0) | add // 0)] | @tsv' <<<"$SNAP_JSON" 2>/dev/null)"
BACKUP_JOBS_FAILED=""
if JOBS_JSON=$(timeout "$AZ_TIMEOUT" az dataprotection job list -g "$BACKUP_RG" --vault-name "$BACKUP_VAULT" \
                  --subscription "$AZ_SUBSCRIPTION" -o json 2>/dev/null); then
    BACKUP_JOBS_FAILED=$(jq -r "$JQ_TS"'now as $now | .[]? | .properties as $p
        | select(($p.startTime // "") != "" and ($now - ($p.startTime | azts)) < 172800)
        | select(($p.status // "") | test("Fail|Cancel"; "i"))
        | [ ($p.startTime | sub("\\..*"; "") | sub("T"; " ")), ($p.dataSourceName // "-"),
            ($p.operation // $p.operationCategory // "-"), $p.status,
            (($p.errorDetails // [])[0].message // "" | .[0:100]) ] | @tsv' <<<"$JOBS_JSON" 2>/dev/null)
    JOBS_NOTE=""
else
    JOBS_NOTE=" (job history unavailable - az extension add -n dataprotection)"
fi
N_BKFAIL=$(count "$BACKUP_JOBS_FAILED")
if [[ -z ${SNAP_N:-} || ${SNAP_N:-0} == 0 ]]; then
    BK_ST=$(worst "$BK_AGENT" FAILED); BK_DETAIL="no '$BACKUP_SNAPSHOT_PREFIX*' snapshots in $BACKUP_RG"
elif (( SNAP_AGE > BACKUP_MAX_AGE_HOURS )); then
    BK_ST=FAILED; BK_DETAIL="newest snapshot is ${SNAP_AGE}h old (limit ${BACKUP_MAX_AGE_HOURS}h) - backups have stopped?"
else
    BK_ST=$BK_AGENT; [[ $BK_ST == DISABLED ]] && BK_ST=HEALTHY
    BK_DETAIL="newest snapshot ${SNAP_AGE}h ago · $SNAP_N snapshots, ${SNAP_GB} GB provisioned"
fi
(( N_BKFAIL > 0 )) && { BK_ST=$(worst "$BK_ST" DEGRADED); BK_DETAIL+=" · $N_BKFAIL failed job(s) in 48h"; }
record service "AKS Backup" "$BK_ST" "$BK_DETAIL$JOBS_NOTE"

# CronJobs: last run failed, or no success within the expected interval for its schedule
CRON_ALL=$(jq -r --slurpfile j "$WORK/jobs.json" --arg ign "$CRONJOB_IGNORE_REGEX" "$JQ_AGE"'
    def maxage: (split(" ") | map(select(length > 0))) as $f
        | if test("^@hourly") then 7200
          elif test("^@(daily|midnight)") then 93600
          elif test("^@weekly") then 691200
          elif test("^@(monthly|yearly|annually)") then 2764800
          elif ($f | length) < 5 then 93600
          elif $f[3] != "*" then
              # runs only in some months (quarterly, twice a year, ...): largest gap between run months + 2 days
              ([$f[3] | split(",")[] | (split("/") as $p | ($p[1] // "1" | tonumber) as $st
                  | (if $p[0] == "*" then [1, 12] elif ($p[0] | test("-")) then ($p[0] | split("-") | map(tonumber))
                     else [($p[0] | tonumber), (if $p[1] then 12 else ($p[0] | tonumber) end)] end) as $r
                  | range($r[0]; $r[1] + 1; $st))] | unique) as $m
              | (if ($m | length) < 2 then 12
                 else ([range(1; $m | length) as $i | $m[$i] - $m[$i - 1]] + [$m[0] + 12 - $m[-1]] | max) end) as $gap
              | ($gap * 31 + 2) * 86400
          elif $f[2] != "*" then 2764800
          elif $f[4] != "*" then 691200
          else 93600 end;
    now as $now | .items[] | select(.spec.suspend != true)
    | select($ign == "" or ("\(.metadata.namespace)/\(.metadata.name)" | test($ign) | not))
    | . as $cj
    | ([$j[0].items[] | select(.metadata.namespace == $cj.metadata.namespace
         and any(.metadata.ownerReferences[]?; .kind == "CronJob" and .name == $cj.metadata.name))]
       | sort_by(.metadata.creationTimestamp) | last) as $lj
    | (if $lj == null then "-"
       elif ($lj.status.succeeded // 0) > 0 then "Succeeded"
       elif ($lj.status.active // 0) > 0 then "Running"
       elif ($lj.status.failed // 0) > 0 then "Failed"
       else "?" end) as $lastrun
    | (if $cj.status.lastSuccessfulTime then ($now - ($cj.status.lastSuccessfulTime | fromdateiso8601)) else null end) as $ok
    | ($cj.spec.schedule | maxage) as $max
    | ($now - ($cj.metadata.creationTimestamp | fromdateiso8601)) as $age
    | (if $lastrun == "Failed" then ["FAILED", "last run failed - kubectl logs job/\($lj.metadata.name) -n \($cj.metadata.namespace)"]
       elif $ok == null and $age > $max then ["FAILED", "has never completed successfully"]
       elif $ok != null and $ok > $max then ["DEGRADED", "no successful run for \($ok | hage) (expected every \($max | hage) or less)"]
       else ["OK", ""] end) as $s
    | [ "\($cj.metadata.namespace)/\($cj.metadata.name)", $cj.spec.schedule,
        (if $ok then "\($ok | hage) ago" else "never" end), $lastrun, $s[0], $s[1] ] | @tsv' "$WORK/cron.json")
CRON_ISSUES=$(awk -F'\t' '$5 != "OK"' <<<"$CRON_ALL")
N_CRON=$(count "$CRON_ALL")
N_CRON_BAD=$(count "$CRON_ISSUES")
if (( N_CRON == 0 )); then
    record platform "CronJobs" "DISABLED" "no CronJobs"
elif grep -q $'\tFAILED\t' <<<"$CRON_ISSUES"; then
    record platform "CronJobs" "FAILED" "$N_CRON_BAD of $N_CRON need attention"
elif (( N_CRON_BAD > 0 )); then
    record platform "CronJobs" "DEGRADED" "$N_CRON_BAD of $N_CRON need attention"
else
    record platform "CronJobs" "HEALTHY" "all $N_CRON ran successfully on schedule"
fi

# Seq - auto-discovered instances: replicas ready, restarts, /health through the API server
# service proxy, and disk usage of $SEQ_DATA_PATH inside the running pod (as on-prem)
SEQ_ROWS=""
SEQ_STATUS=HEALTHY
SEQ_COUNT=0
SEQ_INSTANCES=$(
    jq -r --arg re "$SEQ_NAME_REGEX" '.items[] | select(.metadata.name | test($re)) | ["deploy", .metadata.namespace, .metadata.name] | @tsv' "$WORK/deploy.json"
    jq -r --arg re "$SEQ_NAME_REGEX" '.items[] | select(.metadata.name | test($re)) | ["sts", .metadata.namespace, .metadata.name] | @tsv' "$WORK/sts.json"
)
while IFS=$'\t' read -r kind ns name <&3; do
    [[ -z $name ]] && continue
    SEQ_COUNT=$((SEQ_COUNT + 1))
    st=$(workload_status "$kind" "$ns" "$name")
    ready=$(workload_ready "$kind" "$ns" "$name"); ready=${ready% ready}
    pods=$(jq -r --arg ns "$ns" --arg n "$name" --slurpfile w "$WORK/$kind.json" '
        ($w[0].items[] | select(.metadata.namespace==$ns and .metadata.name==$n) | .spec.selector.matchLabels // {}) as $sel
        | .items[] | select(.metadata.namespace==$ns and ($sel | length) > 0)
        | select(.metadata.labels as $l | $sel | to_entries | all(.value == ($l[.key] // null)))
        | [.metadata.name, ([.status.containerStatuses[]?.restartCount] | add // 0), .status.phase] | @tsv' "$WORK/pods.json")
    restarts=$(awk -F'\t' '{ s += $2 } END { print s + 0 }' <<<"$pods")
    runpod=$(awk -F'\t' '$3 == "Running" { print $1; exit }' <<<"$pods")
    svcport=""
    if [[ -n $runpod ]]; then
        svcport=$(jq -r --arg ns "$ns" --arg pod "$runpod" --slurpfile p "$WORK/pods.json" '
            ($p[0].items[] | select(.metadata.namespace==$ns and .metadata.name==$pod) | .metadata.labels // {}) as $l
            | [.items[] | select(.metadata.namespace==$ns and (.spec.selector // {} | length) > 0)
                | select(.spec.selector | to_entries | all(.value == ($l[.key] // null)))
                | select(.spec.clusterIP != "None")
                | "\(.metadata.name):\(([.spec.ports[] | select(.name == "ui")][0] // [.spec.ports[] | select(.port == 80)][0] // .spec.ports[0]).port)"]
            | first // empty' "$WORK/svc.json")
    fi
    if [[ -z $runpod ]]; then
        health="no running pod"; hstat=FAILED
    elif [[ -z $svcport ]]; then
        health="no service found"; hstat=UNKNOWN
    elif out=$(k get --raw "/api/v1/namespaces/$ns/services/$svcport/proxy/health" 2>&1 </dev/null); then
        health=$(jq -r '.status // empty' <<<"$out" 2>/dev/null); health=${health:-OK}; hstat=HEALTHY
    elif grep -qi forbidden <<<"$out"; then
        health="no permission for services/proxy"; hstat=UNKNOWN
    else
        reason=$(sed -n 's/.*Error from server (\([^)]*\)).*/\1/p' <<<"$out" | head -1)
        health="FAILED (${reason:-$(head -c 60 <<<"$out" | tr '\n' ' ')})"; hstat=FAILED
    fi
    disk="-"; dstat=HEALTHY
    if [[ -n $runpod ]]; then
        use=$(timeout 30 kubectl exec -n "$ns" "$runpod" -- df -P "$SEQ_DATA_PATH" 2>/dev/null </dev/null | awk 'NR == 2 { print $5 }')
        if [[ -n $use ]]; then
            disk=$use; u=${use%\%}
            if   (( u >= SEQ_DISK_CRIT )); then dstat=FAILED
            elif (( u >= SEQ_DISK_WARN )); then dstat=DEGRADED
            fi
        fi
    fi
    inst=$(worst "$(worst "$st" "$hstat")" "$dstat")
    SEQ_STATUS=$(worst "$SEQ_STATUS" "$inst")
    SEQ_ROWS+=$(printf '%s/%s\t%s\t%s\t%s\t%s\t%s' "$ns" "$name" "$ready" "$restarts" "$health" "$disk" "$inst")$'\n'
done 3<<<"$SEQ_INSTANCES"
SEQ_ROWS=${SEQ_ROWS%$'\n'}
if (( SEQ_COUNT == 0 )); then
    record service "Seq" "DISABLED" "no workloads matching $SEQ_NAME_REGEX"
else
    record service "Seq" "$SEQ_STATUS" "$SEQ_COUNT instance(s)"
fi

# Websites - live HTTPS check of every Ingress hostname, from this host (i.e. what visitors see)
site_check() {  # site_check HOST -> host, dns, days, expires, issuer, http, status, note
    local h=$1 ip where pem end days issuer code st note match subject
    if [[ -n $SITE_DNS_SERVER ]] && command -v dig >/dev/null; then
        ip=$(dig +short +time=3 A "$h" @"$SITE_DNS_SERVER" 2>/dev/null | grep -E '^[0-9.]+$' | head -1)
    else
        ip=$(getent ahostsv4 "$h" 2>/dev/null | awk 'NR == 1 { print $1 }')
    fi
    if [[ -z $ip ]]; then
        printf '%s\t-\t-\t-\t-\t-\tFAILED\tDNS name does not resolve\n' "$h"; return
    fi
    where="$ip (elsewhere)"; [[ " $SITE_LB_IPS " == *" $ip "* ]] && where="$ip (this cluster)"
    if [[ $SITE_HTTP_ONLY_CHECK == true ]]; then   # no TLS section for this host on any Ingress -> HTTP-only by design
        local t tls=false
        for t in $SITE_TLS_HOSTS; do
            if [[ $t == "$h" ]] || [[ $t == \*.* && $h == *"${t#\*}" && ${h%"${t#\*}"} != *.* ]]; then tls=true; break; fi
        done
        if ! $tls; then
            code=$(curl -s -o /dev/null -w '%{http_code}' --max-time "$SITE_TIMEOUT" --resolve "$h:80:$ip" "http://$h/" 2>/dev/null); code=${code:-000}
            st=OK; note="HTTP only - no TLS configured on its Ingress (checked on port 80)"
            if   [[ $code == 000 ]]; then st=DEGRADED; note="HTTP only - no answer on port 80"
            elif [[ $code == 5* ]];  then st=DEGRADED; note="HTTP only - site returns HTTP $code"; fi
            [[ $where == *elsewhere* && $st != OK ]] && note+=" - DNS doesn't point at this cluster; is the Ingress still needed?"
            printf '%s\t%s\t-\t-\t%s\t%s\t%s\t%s\n' "$h" "$where" "none (HTTP)" "$code" "$st" "$note"; return
        fi
    fi
    pem=$(echo | timeout "$SITE_TIMEOUT" openssl s_client -connect "$ip:443" -servername "$h" 2>/dev/null | openssl x509 2>/dev/null)
    code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time "$SITE_TIMEOUT" --resolve "$h:443:$ip" "https://$h/" 2>/dev/null); code=${code:-000}
    if [[ -z $pem ]]; then
        printf '%s\t%s\t-\t-\t-\t%s\tFAILED\tno HTTPS answer on port 443\n' "$h" "$where" "$code"; return
    fi
    end=$(openssl x509 -noout -enddate <<<"$pem" | cut -d= -f2)
    days=$(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
    issuer=$(openssl x509 -noout -issuer <<<"$pem" | sed -nE 's/.*(^|, |=)O ?= ?([^,]+).*/\2/p')
    match=$(openssl x509 -noout -checkhost "$h" <<<"$pem" 2>/dev/null)
    subject=$(openssl x509 -noout -subject <<<"$pem" 2>/dev/null)
    st=OK; note=""
    if [[ $subject == *"Ingress Controller Fake Certificate"* ]]; then
        st=FAILED; issuer="ingress default"
        note="no TLS certificate configured for this host - ingress controller's built-in fake certificate (browsers show a warning)"
    elif [[ $issuer == Fortinet* && $code == 403 ]]; then
        st=FAILED
        note="this network's FortiGate blocked the site because its real certificate is invalid (dates shown are the real certificate's)"
        (( days < 0 )) && note="certificate EXPIRED $(( -days )) days ago - $note"
    elif (( days < 0 ));                 then st=FAILED;   note="certificate EXPIRED $(( -days )) days ago"
    elif [[ $match == *"NOT match"* ]];  then st=FAILED;   note="certificate is for a different name"
    elif (( days < CERT_WARN_DAYS ));    then st=DEGRADED; note="certificate expires in $days days"
    elif [[ $code == 000 ]];             then st=DEGRADED; note="no HTTP response"
    elif [[ $code == 5* ]];              then st=DEGRADED; note="site returns HTTP $code"
    fi
    [[ $where == *elsewhere* && $st != OK ]] && note+=" - DNS doesn't point at this cluster; is the Ingress still needed?"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$h" "$where" "$days" "$(date -d "$end" +%d-%b-%Y)" "${issuer:-?}" "$code" "$st" "$note"
}
SITE_ALL=""; SITE_ISSUES=""
if ! $SITE_CHECK_ENABLED; then
    record service "Websites" "DISABLED" "SITE_CHECK_ENABLED=false"
elif ! command -v openssl >/dev/null || ! command -v curl >/dev/null; then
    record service "Websites" "UNKNOWN" "openssl and curl are needed for the website check"
else
    SITE_LB_IPS=$(jq -r '[.items[].status.loadBalancer.ingress[]?.ip // empty] | unique | join(" ")' "$WORK/ing.json")
    SITE_HOSTS=$(jq -r '[.items[] | (.spec.rules[]?.host // empty), (.spec.tls[]?.hosts[]? // empty)]
                        | unique | .[] | select(startswith("*") | not)' "$WORK/ing.json")
    [[ -n $SITE_EXCLUDE_REGEX ]] && SITE_HOSTS=$(grep -Ev "$SITE_EXCLUDE_REGEX" <<<"$SITE_HOSTS")
    export -f site_check
    SITE_TLS_HOSTS=$(jq -r '[.items[] | .spec.tls[]?.hosts[]? // empty] | unique | join(" ")' "$WORK/ing.json")
    export SITE_LB_IPS SITE_TIMEOUT CERT_WARN_DAYS SITE_DNS_SERVER SITE_HTTP_ONLY_CHECK SITE_TLS_HOSTS
    [[ -n $SITE_HOSTS ]] && SITE_ALL=$(printf '%s\n' "$SITE_HOSTS" \
        | xargs -r -P "$SITE_PARALLEL" -I{} bash -c 'site_check "$1"' _ {} | sort)
    SITE_ISSUES=$(awk -F'\t' '$7 != "OK"' <<<"$SITE_ALL")
    N_SITES=$(count "$SITE_ALL")
    N_SITE_FAIL=$(awk -F'\t' '$7 == "FAILED"' <<<"$SITE_ALL" | wc -l)
    N_SITE_WARN=$(awk -F'\t' '$7 == "DEGRADED"' <<<"$SITE_ALL" | wc -l)
    N_SITE_ELSE=$(grep -c 'elsewhere' <<<"$SITE_ALL")
    if   (( N_SITES == 0 ));     then SITE_ST=UNKNOWN
    elif (( N_SITE_FAIL > 0 ));  then SITE_ST=FAILED
    elif (( N_SITE_WARN > 0 ));  then SITE_ST=DEGRADED
    else SITE_ST=HEALTHY; fi
    N_SITE_HTTP=$(grep -c 'HTTP only' <<<"$SITE_ALL")
    record service "Websites" "$SITE_ST" "$N_SITES checked ($N_SITE_HTTP HTTP-only) · $N_SITE_FAIL failed, $N_SITE_WARN warning · $N_SITE_ELSE resolve outside this cluster"
fi

##############################################################################
# STORAGE, CERTIFICATES, EVENTS
##############################################################################

PVC_ISSUES=$(jq -r '.items[] | select(.status.phase != "Bound")
    | ["\(.metadata.namespace)/\(.metadata.name)", .status.phase, (.spec.storageClassName // "-")] | @tsv' "$WORK/pvc.json")

if $CERTS_OK; then
    jq -c '
        now as $now | .items[]
        | ([.status.conditions[]? | select(.type=="Ready")][0]) as $c
        | (.status.notAfter // null) as $na
        | {
            name:   "\(.metadata.namespace)/\(.metadata.name)",
            ready:  ($c.status == "True"),
            reason: ($c.reason // "NotReady"),
            msg:    (($c.message // "") | gsub("[\n\t]"; " ") | .[0:100]),
            na:     ($na // "-"),
            exp:    (if $na then (($na | fromdateiso8601) < $now) else false end),
            d:      (if $na then ((($na | fromdateiso8601) - $now) / 86400 | floor) else null end),
            ago:    (if $na then (($now - ($na | fromdateiso8601)) / 86400 | floor) else null end)
          }' "$WORK/certs.json" > "$WORK/certs.ndjson"

    CERT_BROKEN=$(jq -rs --argjson stale "$CERT_STALE_DAYS" '
        map(select((.ready | not) or .exp))
        | map(select((.exp | not) or .ago <= $stale))
        | sort_by(.ago // -1) | .[]
        | [ .name,
            (if .exp then "Expired" else .reason end),
            (if .d == null then "never issued" elif .exp then "expired \(.ago) days ago" else "valid \(.d) more days" end),
            .msg ] | @tsv' "$WORK/certs.ndjson")

    CERT_STALE=$(jq -rs --argjson stale "$CERT_STALE_DAYS" '
        map(select(.exp and .ago > $stale))
        | sort_by(.ago) | .[]
        | [ .name, "\(.ago) days ago", (.na | sub("T.*"; "")) ] | @tsv' "$WORK/certs.ndjson")

    CERT_EXPIRING=$(jq -rs --argjson days "$CERT_WARN_DAYS" '
        map(select(.ready and (.exp | not) and .d != null and .d < $days))
        | sort_by(.d) | .[]
        | [ .name, "in \(.d) days", .na ] | @tsv' "$WORK/certs.ndjson")
    CERT_EMPTY="None"
else
    CERT_BROKEN=""
    CERT_STALE=""
    CERT_EXPIRING=""
    CERT_EMPTY="Could not query certificates.cert-manager.io"
    PROBLEMS=$((PROBLEMS + 1))
fi

WARNING_EVENTS=$(jq -r --arg ign "$EVENT_IGNORE_REASONS" '
    [.items[] | select($ign == "" or ((.reason // "") | test($ign) | not))
     | . + {ts: (.lastTimestamp // .eventTime // .metadata.creationTimestamp)}]
    | sort_by(.ts) | reverse | .[0:15][]
    | [(.ts | sub("T"; " ") | sub("(\\.[0-9]+)?Z$"; "")), .metadata.namespace,
       "\(.involvedObject.kind)/\(.involvedObject.name)", .reason,
       ((.message // "") | gsub("[\n\t]"; " ") | .[0:120])] | @tsv' "$WORK/events.json")

ERRORS=$(cat "$WORK/errors.txt" 2>/dev/null)

##############################################################################
# OVERALL STATUS
##############################################################################

N_CERT_BAD=$(count "$CERT_BROKEN")
N_CERT_STALE=$(count "$CERT_STALE")
N_CERT_EXP=$(count "$CERT_EXPIRING")
N_PVC=$(count "$PVC_ISSUES")
N_QUEUE=$(count "$QUEUE_ISSUES")
N_NEW=$(count "$NEW_ISSUES")
N_RESOLVED=$(count "$RESOLVED_ISSUES")

if (( PROBLEMS + FAILED + N_CERT_BAD + N_CERT_EXP + N_PVC == 0 )); then
    OVERALL="HEALTHY"
    SUBJECT="[$CLUSTER] AKS Health - OK"
else
    OVERALL="ATTENTION REQUIRED"
    SUBJECT="[$CLUSTER] AKS Health - ATTENTION REQUIRED ($FAILED problem pods, $PROBLEMS unhealthy components)"
fi

SUMMARY_TSV=$(printf '%s\t%s\n' \
    "Unhealthy components"    "$PROBLEMS" \
    "Problem pods"            "$FAILED ($N_NEW new, $N_RESOLVED resolved)" \
    "RabbitMQ queue issues"   "$N_QUEUE" \
    "Websites"                "$(count "$SITE_ISSUES") with problems (live HTTPS check)" \
    "CronJobs"                "$N_CRON_BAD of $N_CRON need attention" \
    "Log ingestion"           "yesterday ${Y_GB:-?} GB, today so far ${T_GB:-?} GB (normal ${BASE_GB:-?} GB/day)" \
    "Certificates"            "$N_CERT_BAD broken, $N_CERT_EXP expiring within ${CERT_WARN_DAYS}d, $N_CERT_STALE long-expired (not counted)" \
    "PVCs not bound"          "$N_PVC" \
    "Known issues"            "$N_KNOWN (not counted)")

##############################################################################
# REPORT BODY - shared by text and HTML
##############################################################################

report_body() {
    out_status "Platform Health"   "$PLATFORM_TSV"
    out_status "Critical Services" "$SERVICE_TSV"

    out_table "Website Problems (live HTTPS check)" $'Host\tDNS\tDays left\tExpires\tIssuer\tHTTP\tStatus\tProblem' "$SITE_ISSUES" \
        "$( [[ -n $SITE_ALL ]] && echo "All $(count "$SITE_ALL") websites OK" || echo "Not checked")" 7
    out_table "RabbitMQ Queue Issues" $'Namespace\tQueue\tWaiting\tUnacked\tConsumers\tPods\tStatus\tAction\tLast error in app log' "$QUEUE_ISSUES" \
        "$($QUEUES_CHECKED && echo "All queues have a consumer per pod" || echo "Queues not checked")" 7
    out_table "Top Log Producers (last 15 min)" $'Namespace\tPod\tLines\tStatus' "$LOG_TOP" "No data" 4
    out_table "Busy Pods (>= ${BUSY_POD_MILLICORES}m CPU)" $'Namespace\tPod\tCPU\tMemory' "$BUSY_PODS" "None" 3
    out_table "CronJob Issues" $'CronJob\tSchedule\tLast success\tLast run\tStatus\tProblem' "$CRON_ISSUES" "None" 5

    out_table "New Issues Since Last Run"      "Pod" "$NEW_ISSUES"
    out_table "Resolved Issues Since Last Run" "Pod" "$RESOLVED_ISSUES"
    out_table "Active Pod Issues" $'Namespace\tPod\tReason\tReady\tRestarts\tAge' "$ACTIVE_ISSUES" "None" 3
    out_table "Known / Ignored Issues (KNOWN_ISSUE_PODS)" $'Namespace\tPod\tReason\tReady\tRestarts\tAge' "$KNOWN_ISSUES" "None"
    out_table "Container Restarts (last 24h)" $'Pod\tContainer\tReason\tExit code\tRestarts' "$RECENT_RESTARTS" "None" 3

    out_table "Deployment Issues"  $'Deployment\tReady\tAvailable\tUpdated' "$DEPLOYMENT_ISSUES"
    out_table "DaemonSet Issues"   $'DaemonSet\tReady\tUnavailable'         "$DAEMONSET_ISSUES"
    out_table "StatefulSet Issues" $'StatefulSet\tReady'                    "$STATEFULSET_ISSUES"

    out_table "Node Pools" $'Pool\tMode\tNodes\tScaling\tVM size\tK8s\tNode image\tImage status\tState' "$POOL_ROWS" "No data"
    out_table "Nodes"         $'Node\tPool\tStatus\tKubelet\tAge' "$NODE_LIST"
    out_table "Node Pressure" $'Node\tCondition'                  "$NODE_PRESSURE" "None" 2
    out_table "Node CPU, Memory & Disk" $'Node\tCPU\tMemory\tFullest disk\tStatus' "$NODE_RES" "metrics-server data unavailable" 5

    out_table "Log Analytics Ingestion (per day, UTC)" $'Day\tBillable' "$LA_DAILY_ROWS" "No data"
    out_table "Log Analytics Tables (last 24h)"        $'Table\tBillable' "$LA_TABLES" "No data"

    out_table "PVC Issues" $'PVC\tPhase\tStorage class' "$PVC_ISSUES"
    out_table "Failed Backup Jobs (48h)" $'Started (UTC)\tData source\tOperation\tStatus\tError' "$BACKUP_JOBS_FAILED" "None" 4
    out_table "RabbitMQ Pods" $'Namespace\tPod\tPhase\tReady\tRestarts' "$RABBIT_PODS" "No RabbitMQ pods found"
    out_table "Seq Instances" $'Instance\tReady\tRestarts\tHealth\tDisk ('"$SEQ_DATA_PATH"$')\tStatus' "$SEQ_ROWS" "No Seq instances found"
    out_table "All Websites (live HTTPS check)" $'Host\tDNS\tDays left\tExpires\tIssuer\tHTTP\tStatus\tProblem' "$SITE_ALL" "Not checked"

    out_table "Certificates Needing Attention"             $'Certificate\tReason\tStatus\tMessage' "$CERT_BROKEN"   "$CERT_EMPTY" 3
    out_table "Certificates Expiring in $CERT_WARN_DAYS Days"  $'Certificate\tExpires\tExpiry date'    "$CERT_EXPIRING" "$CERT_EMPTY" 2
    out_table "Stuck ACME Challenges"                      $'Domain\tState\tAge\tReason'          "$STUCK_CHALLENGES" "None" 2
    out_table "Long-Expired Certificates (over $CERT_STALE_DAYS days, probably retired sites)" \
                                                              $'Certificate\tExpired\tOn'             "$CERT_STALE"    "None"

    out_pre "Top CPU Pods"    "$TOP_CPU" "metrics-server unavailable"
    out_pre "Top Memory Pods" "$TOP_MEM" "metrics-server unavailable"

    out_table "Latest Warning Events" $'Time (UTC)\tNamespace\tObject\tReason\tMessage' "$WARNING_EVENTS"

    [[ -n $ERRORS ]] && out_pre "Collection Errors" "$ERRORS"
    return 0
}

# Number tiles at the top of the email (name, value, status -> colour)
tile_st() { [[ $1 =~ ^[0-9]+$ ]] || { echo DISABLED; return; }; (( $1 > 0 )) && echo "${2:-FAILED}" || echo HEALTHY; }
N_SITE_BAD=$(count "$SITE_ISSUES")
TILES_TSV=$(printf '%s\t%s\t%s\n' \
    "Unhealthy components" "$PROBLEMS"                    "$(tile_st "$PROBLEMS")" \
    "Problem pods"         "$FAILED"                      "$(tile_st "$FAILED")" \
    "Websites with issues" "$N_SITE_BAD"                  "$(tile_st "$N_SITE_BAD")" \
    "CronJobs to check"    "$N_CRON_BAD"                  "$(tile_st "$N_CRON_BAD" DEGRADED)" \
    "RabbitMQ queues"      "$N_QUEUE"                     "$(tile_st "$N_QUEUE" DEGRADED)" \
    "Certificates to fix"  "$((N_CERT_BAD + N_CERT_EXP))" "$(tile_st $((N_CERT_BAD + N_CERT_EXP)) DEGRADED)")

{
    FMT=text
    echo "======================================================"
    echo " AKS Health Summary - $CLUSTER ($AKS_RG)"
    echo " $RUN_DATE"
    echo "======================================================"
    echo
    echo "STATUS: $OVERALL"
    [[ $OVERALL != HEALTHY ]] && printf '%s\n' "$SUMMARY_TSV" | text_cols | sed 's/^/  /'
    report_body
} > "$REPORT_TXT"

{
    FMT=html
    if [[ $OVERALL == HEALTHY ]]; then
        html_open "$(colour_for HEALTHY)" "AKS Health: OK" "$CLUSTER · $RUN_DATE"
        out_tiles "$TILES_TSV"
    else
        html_open "$(colour_for FAILED)" "AKS Health: ATTENTION REQUIRED" "$CLUSTER · $RUN_DATE"
        out_tiles "$TILES_TSV"
        out_table "Summary" "" "$SUMMARY_TSV"
    fi
    report_body
    html_close
} > "$REPORT_HTML"

##############################################################################
# DELIVER
##############################################################################

cp "$CURRENT_FAILED" "$PREVIOUS_FAILED"
$QUEUES_CHECKED && printf '%s\n' "$NEW_QUEUE_STATE" > "$QUEUE_STATE"
send_report "$SUBJECT"

# --- publish results to Prometheus for the Grafana dashboards ---
[[ -n ${EB_AGE:-} ]] && metric cabi_health_etcd_backup_age_seconds "$(awk -v h="$EB_AGE" 'BEGIN{print h*3600}')"
metric cabi_health_etcd_db_used_percent "${E_PCT:-}"
metric cabi_health_k8s_support_days_left "${K8S_DAYS:-}"
metric cabi_health_build_agents_connected "${BA_OK:-}"
metric cabi_health_build_agents_total "${BA_TOTAL:-}"
metric cabi_health_problems "${PROBLEMS:-}"
metric cabi_health_overall_healthy "$([[ ${OVERALL:-} == HEALTHY ]] && echo 1 || echo 0)"
push_metrics || true
[[ $OVERALL == HEALTHY ]] && exit 0 || exit 1

###############################################################################
# SETUP NOTES (run once on the Linux host that runs the on-prem script)
#
# 1. Tools:   az CLI, kubectl, kubelogin, jq
#               az aks install-cli                 # installs kubectl + kubelogin
#               az extension add -n log-analytics
#               az extension add -n dataprotection # optional, for backup job history
#
# 2. Identity: currently runs as your own account (az login --use-device-code). When the login
#    expires the script emails "CRITICAL: Azure CLI not logged in" - just log in again.
#    Later, to make it independent of a person, create a service principal with:
#               - Reader                          on resource group production-aks
#               - Log Analytics Reader            on workspace log-lzs-uksouth-infra-jwp
#               - Azure Kubernetes Service RBAC Reader  on the cluster (read everything)
#               - pods/exec in namespace 'production' for the RabbitMQ checks, e.g. a small
#                 Role/RoleBinding allowing create on pods/exec for rabbit-server-* only
#             az login --service-principal -u <appId> --tenant <tenantId> --certificate ~/aks-health-sp.pem
#
# 3. Kubeconfig for cron (non-interactive Entra ID login via the az CLI session):
#               az aks get-credentials -g production-aks -n aks-production \
#                   --subscription 5fe68b07-2c76-43d6-82e7-cf27c270d878 \
#                   --file ~/.kube/aks-production.config
#               kubelogin convert-kubeconfig -l azurecli --kubeconfig ~/.kube/aks-production.config
#
# 4. Test, then schedule (e.g. weekdays 07:30, 30 min after the on-prem report):
#               ~/scripts/aks-health-summary.sh --dry-run
#               30 7 * * 1-5  $HOME/scripts/aks-health-summary.sh >> $HOME/aks-health/cron.log 2>&1
###############################################################################
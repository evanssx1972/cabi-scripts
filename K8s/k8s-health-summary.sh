#!/usr/bin/env bash
###############################################################################
# k8s-health-summary.sh
# Kubernetes health report emailed to the platform team (HTML + plain text).
#
# Usage:  k8s-health-summary.sh [--dry-run]
#         --dry-run   print the text report instead of emailing it
#                     (the HTML version is always saved to $STATE_DIR/last-report.html)
#
# Exit codes: 0 = healthy, 1 = attention required, 2 = API unreachable
# Requires:   kubectl, jq, flock, sendmail (falls back to plain-text 'mail')
###############################################################################

set -uo pipefail

# cron runs with a minimal environment
export PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"

##############################################################################
# CONFIG
##############################################################################

RECIPIENTS=(s.evans@cabi.org s.steele@cabi.org p.barton@cabi.org)
MAIL_FROM=""                       # e.g. "K8s Health <k8s-health@cabi.org>"; empty = system default
SENDMAIL="${SENDMAIL:-/usr/sbin/sendmail}"

STATE_DIR="$HOME/k8s-health"
DISK_THRESHOLD=80        # % used, filesystems on THIS host
CERT_WARN_DAYS=14        # cert-manager renews LE certs at 30 days left, so warn below that
CERT_STALE_DAYS=90       # certs expired longer than this are listed separately as probably-retired sites
POD_GRACE_SECONDS=600    # ignore Pending/ContainerCreating/NotReady pods younger than this
KUBECTL_TIMEOUT=30s

# Seq: every Deployment/StatefulSet whose name matches this regex is checked
SEQ_NAME_REGEX='(^|-)seq($|-)'
SEQ_DATA_PATH=/data      # Seq's storage path inside the container (checked with df)

# RabbitMQ: namespaces to check, and the name pattern of the RabbitMQ StatefulSet/Deployment
RABBIT_NAMESPACES=(development staging)
RABBIT_NAME_REGEX='rabbit'

# etcd backup: status file written by /usr/local/sbin/etcd-backup.sh on this master
ETCD_BACKUP_STATUS_FILE=/var/log/etcd-backup.status
ETCD_BACKUP_MAX_AGE_HOURS=26     # older than this = backup has stopped running

# etcd database size vs its quota (default quota 2 GB; at 100% the cluster stops accepting changes)
ETCD_DB_WARN_PCT=60
ETCD_DB_CRIT_PCT=80

# Cluster (control-plane) certificates: warn this many days before the API server cert expires
APISERVER_CERT_WARN_DAYS=30

# Kubernetes version support: warn this many days before the running version goes out of support.
# Dates are fetched weekly from endoflife.date; this table is used if that isn't reachable.
K8S_EOL_WARN_DAYS=60
K8S_EOL_FALLBACK="1.33=2026-06-28 1.34=2026-10-27 1.35=2027-02-28 1.36=2027-06-28"
# While an upgrade is planned, the version line shows PLANNED (blue, not counted as a problem) with this text instead of
# DEGRADED/FAILED. Empty it once upgraded. After K8S_UPGRADE_PLANNED_UNTIL it alerts again.
K8S_UPGRADE_PLANNED='upgrade planned - work plan W004 (dev, staging and AKS to a supported version), due 30 Nov 2026'
K8S_UPGRADE_PLANNED_UNTIL=2026-12-31

# Versions that should be the same everywhere (Platform Health "Versions" line, "Node Versions" and
# "Component Versions" tables). Ubuntu release / kernel differences are normal mid-patching: they report as
# VERSION_OS_DRIFT_STATUS (INFO = blue, not a problem). kubelet, containerd or component differences are DEGRADED.
VERSION_OS_DRIFT_STATUS=INFO
# One line per component: "Display name;namespace regex;pod name regex;image regex"
# The version is the image tag of the matching container(s) in the running pods.
COMPONENT_VERSIONS=(
    "API server;^kube-system$;^kube-apiserver-;kube-apiserver"
    "Controller manager;^kube-system$;^kube-controller-manager-;kube-controller-manager"
    "Scheduler;^kube-system$;^kube-scheduler-;kube-scheduler"
    "etcd;^kube-system$;^etcd-;/etcd"
    "kube-proxy;^kube-system$;^kube-proxy-;kube-proxy"
    "CoreDNS;^kube-system$;^coredns-;coredns"
    "Calico;.;^calico-node-;calico/node"
    "Longhorn manager;^longhorn-system$;^longhorn-manager-;longhorn-manager"
    "Longhorn instance manager;^longhorn-system$;^instance-manager-;longhorn-instance-manager"
    "Longhorn engine image;^longhorn-system$;^engine-image-;longhorn-engine"
    "MetalLB;^metallb-system$;^(speaker|controller)-;metallb"
    "cert-manager;^cert-manager$;^cert-manager-[a-z0-9]+-[a-z0-9]+$;cert-manager-controller"
    "Ingress (ingress-nginx);^ingress-nginx$;controller;ingress-nginx/controller"
    "Ingress (F5 NGINX);^nginx-nic$;ingress;nginx"
    "RabbitMQ;^(development|staging)$;^rabbit-server-;rabbitmq"
    "Prometheus;^monitoring$;^prometheus-;prometheus/prometheus"
    "Grafana;.;grafana;grafana/grafana"
    "Seq;.;seq;datalust/seq"
)

# Dashboard linked from the button at the bottom of the email
DASH_URL="https://internal-grafana.cabi.org/d/cabi-k8s-health"
DASH_NAME="Kubernetes Health"

# Node memory/disk on ALL nodes (from Prometheus), % used
NODE_MEM_WARN=85;  NODE_MEM_CRIT=92
# Node reboots (node-reboot-check DaemonSet): a pending reboot shows blue (INFO) for this many days, then amber
# (DEGRADED, counted as a problem). Ubuntu flags a reboot after kernel and some library updates.
REBOOT_GRACE_DAYS=3
NODE_DISK_WARN=80; NODE_DISK_CRIT=90
PROMETHEUS_SVC=monitoring/prom-stack-kube-prometheus-prometheus:9090   # namespace/service:port

# Grafana instances people actually use (namespace/deployment)
GRAFANA_DEPLOYMENTS=(monitoring/grafana)

# Build agents: namespace, and the log line that proves an agent is connected to Azure DevOps
BUILD_AGENT_NS=build-agents
BUILD_AGENT_OK_PATTERN='Listening for Jobs'

# Known issues: pods you've acknowledged. They are listed in a separate "Known / Ignored" section
# and don't count towards ATTENTION REQUIRED. Each entry is a regex matched against "namespace/pod".
# Remove an entry once the problem is fixed.
KNOWN_ISSUE_PODS=(
    # 'staging/eva-adminapi-.*'                              # stuck Terminating since Jan 2026
    # 'staging/insightreporting-microservice-adminapi-.*'    # stuck Terminating
    # 'monitoring/prom-stack-grafana-.*'                     # unused Grafana, sidecars crash-looping
)

DRY_RUN=false
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true

CURRENT_FAILED="$STATE_DIR/current-failed.txt"
PREVIOUS_FAILED="$STATE_DIR/failed-pods.last"

mkdir -p "$STATE_DIR"
touch "$PREVIOUS_FAILED"

# Only one run at a time
exec 9>"$STATE_DIR/.lock"
flock -n 9 || { echo "Another run is already in progress" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
REPORT_TXT="$WORK/report.txt"
REPORT_HTML="$WORK/report.html"

for bin in kubectl jq; do
    command -v "$bin" >/dev/null || { echo "Missing dependency: $bin" >&2; exit 2; }
done

##############################################################################
# GENERAL HELPERS
##############################################################################

k() { kubectl --request-timeout="$KUBECTL_TIMEOUT" "$@"; }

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
source /home/its/scripts/cabi-push-metrics.sh
record() {  # record platform|service NAME STATUS [DETAIL]
    component "$2" "$3" "${4:-}"
    local row
    row=$(printf '%s\t%s\t%s' "$2" "$3" "${4:-}")
    if [[ $1 == platform ]]; then PLATFORM_TSV+="$row"$'\n'; else SERVICE_TSV+="$row"$'\n'; fi
    [[ $3 == HEALTHY || $3 == DISABLED || $3 == INFO || $3 == PLANNED ]] || PROBLEMS=$((PROBLEMS + 1))
}

JQ_AGE='def hage: if . < 3600 then "\((./60)|floor)m" elif . < 86400 then "\((./3600)|floor)h" else "\((./86400)|floor)d" end;'

##############################################################################
# OUTPUT HELPERS (text + HTML)
# All report sections go through out_status / out_table / out_pre, which
# render to whichever format $FMT is set to.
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
TD_STYLE="padding:4px 6px;border-bottom:1px solid #eeeeee;color:#222222;vertical-align:top;"
EMPTY_STYLE="${FONT}font-size:12px;color:#999999;margin:4px 0;"
PRE_STYLE="font-family:Consolas,Menlo,monospace;font-size:11px;background:#f5f5f5;border:1px solid #e0e0e0;padding:8px;margin:4px 0;white-space:pre;"

# Align tab-separated columns for the text report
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
        printf '%s' "$2" | awk -F'\t' 'NF { printf "%-24s %-9s %s\n", $1, $2, $3 }'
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
    local b="=_k8s_health_$(date +%s)_$$"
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

##############################################################################
# COLLECT (one API call per resource type, reused below)
##############################################################################

CLUSTER=$(kubectl config current-context 2>/dev/null || echo "unknown")
RUN_DATE=$(date '+%a %d %b %Y %H:%M %Z')

if ! fetch nodes nodes || ! fetch pods pods -A; then
    ERRS=$(cat "$WORK/errors.txt")
    { echo "Kubernetes API for '$CLUSTER' is UNREACHABLE"; echo "$RUN_DATE"; echo; echo "$ERRS"; } > "$REPORT_TXT"
    {
        FMT=html
        html_open "#b71c1c" "CRITICAL: Kubernetes API unreachable" "$CLUSTER · $RUN_DATE"
        out_pre "kubectl errors" "$ERRS"
        html_close
    } > "$REPORT_HTML"
    send_report "[$CLUSTER] Kubernetes Health - CRITICAL: API unreachable"
    exit 2   # state file deliberately left untouched
fi

fetch deploy deployments -A
fetch sts    statefulsets -A
fetch ds     daemonsets -A
fetch pvc    pvc -A
fetch svc    services -A
fetch events events -A --field-selector type=Warning
LONGHORN_OK=true; fetch lhvol volumes.longhorn.io -n longhorn-system || LONGHORN_OK=false
CERTS_OK=true;    fetch certs certificates.cert-manager.io -A        || CERTS_OK=false

TOP_NODES=$(k top nodes 2>/dev/null)
TOP_CPU=$(k top pods -A --sort-by=cpu 2>/dev/null | head -16)
TOP_MEM=$(k top pods -A --sort-by=memory 2>/dev/null | head -16)

##############################################################################
# PLATFORM HEALTH
##############################################################################

# Nodes
TOTAL_NODES=$(jq '.items | length' "$WORK/nodes.json")
READY_NODES=$(jq '[.items[] | select(any(.status.conditions[]?; .type=="Ready" and .status=="True"))] | length' "$WORK/nodes.json")
CORDONED=$(jq -r '[.items[] | select(.spec.unschedulable==true) | .metadata.name] | join(", ")' "$WORK/nodes.json")
NODE_PRESSURE=$(jq -r '.items[] | .metadata.name as $n | .status.conditions[]?
    | select((.type | test("Pressure|NetworkUnavailable")) and .status=="True")
    | "\($n)\t\(.type)"' "$WORK/nodes.json")
NODE_LIST=$(jq -r '.items[] | [
      .metadata.name,
      ((if any(.status.conditions[]?; .type=="Ready" and .status=="True") then "Ready" else "NotReady" end)
        + (if .spec.unschedulable then ",SchedulingDisabled" else "" end)),
      .status.nodeInfo.kubeletVersion
    ] | @tsv' "$WORK/nodes.json")

if (( TOTAL_NODES == 0 )); then NODE_STATUS=FAILED
elif (( READY_NODES == TOTAL_NODES )) && [[ -z "$NODE_PRESSURE" ]]; then NODE_STATUS=HEALTHY
else NODE_STATUS=DEGRADED; fi
record platform "Nodes" "$NODE_STATUS" "$READY_NODES/$TOTAL_NODES Ready${CORDONED:+ · cordoned: $CORDONED}"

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

# etcd backup - reads the one-line status file left by the nightly backup job:
#   "OK <utc-time> <file> <size> (...)"  or  "FAILED <utc-time> <reason>"
if [[ ! -r $ETCD_BACKUP_STATUS_FILE ]]; then
    record platform "etcd Backup" "MISSING" "no status file $ETCD_BACKUP_STATUS_FILE (backup not installed on this host?)"
else
    read -r EB_STATE EB_TIME EB_REST < "$ETCD_BACKUP_STATUS_FILE"
    EB_EPOCH=$(date -d "$EB_TIME" +%s 2>/dev/null || echo 0)
    EB_AGE=$(( ($(date +%s) - EB_EPOCH) / 3600 ))
    if [[ $EB_STATE != OK ]]; then
        record platform "etcd Backup" "FAILED" "last run failed ${EB_AGE}h ago: $EB_REST"
    elif (( EB_AGE > ETCD_BACKUP_MAX_AGE_HOURS )); then
        record platform "etcd Backup" "FAILED" "last successful backup was ${EB_AGE}h ago (limit ${ETCD_BACKUP_MAX_AGE_HOURS}h) - is the nightly job running?"
    else
        record platform "etcd Backup" "HEALTHY" "${EB_AGE}h ago: $EB_REST"
    fi
fi

# etcd cluster health: members, alarms, database size vs quota
etcd_ctl() {
    k -n kube-system exec "$ETCD_POD" -- etcdctl --endpoints=https://127.0.0.1:2379 \
        --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
        --key=/etc/kubernetes/pki/etcd/server.key "$@"
}
human() { awk -v b="$1" 'BEGIN { if (b >= 1073741824) printf "%.1f GB", b/1073741824; else printf "%.0f MB", b/1048576 }'; }

ETCD_POD=$(jq -r --arg me "etcd-$(hostname -s)" '
    [.items[] | select(.metadata.namespace=="kube-system" and (.metadata.labels.component // "")=="etcd"
                       and .status.phase=="Running") | .metadata.name]
    | ((map(select(. == $me)) + .)[0]) // empty' "$WORK/pods.json")
if [[ -z $ETCD_POD ]]; then
    record platform "etcd" "UNKNOWN" "no running etcd pod found in kube-system"
elif ! ES=$(etcd_ctl endpoint status --cluster -w json 2>>"$WORK/errors.txt"); then
    record platform "etcd" "FAILED" "could not get status from $ETCD_POD"
else
    ALARMS=$(etcd_ctl alarm list 2>>"$WORK/errors.txt" | tr '\n' ' ')
    read -r E_MEMBERS E_ERRS E_DB E_USE E_QUOTA <<<"$(jq -r '[ length,
            ([.[] | (.Status.errors // []) | length] | add // 0),
            ([.[].Status.dbSize] | max), ([.[].Status.dbSizeInUse] | max),
            ([.[].Status.dbSizeQuota // 0] | max) ] | @tsv' <<<"$ES")"
    (( E_QUOTA > 0 )) || E_QUOTA=2147483648
    E_PCT=$(( E_DB * 100 / E_QUOTA ))
    E_DETAIL="$E_MEMBERS members, DB $(human "$E_DB") of $(human "$E_QUOTA") limit (${E_PCT}%), $(human "$E_USE") in use"
    if [[ -n ${ALARMS// /} ]]; then             E_ST=FAILED;   E_DETAIL="ALARM: $ALARMS - $E_DETAIL"
    elif (( E_MEMBERS < 2 ));  then             E_ST=FAILED
    elif (( E_PCT >= ETCD_DB_CRIT_PCT )); then  E_ST=FAILED
    elif (( E_MEMBERS < 3 || E_ERRS > 0 || E_PCT >= ETCD_DB_WARN_PCT )); then E_ST=DEGRADED
    else E_ST=HEALTHY; fi
    (( E_PCT >= ETCD_DB_WARN_PCT && E_USE * 2 < E_DB )) && E_DETAIL+=" - mostly free space, run etcd-defrag.sh"
    (( E_ERRS > 0 )) && E_DETAIL+=" - $E_ERRS member error(s)"
    record platform "etcd" "$E_ST" "$E_DETAIL"
fi

# Cluster certificates: expiry of the API server certificate (kubeadm renews all control-plane
# certificates together, on upgrade or with 'kubeadm certs renew all')
API_URL=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}' 2>/dev/null)
API_HOSTPORT=${API_URL#https://}; API_HOSTPORT=${API_HOSTPORT%%/*}
API_CERT_END=$(echo | timeout 15 openssl s_client -connect "$API_HOSTPORT" -servername "${API_HOSTPORT%%:*}" 2>/dev/null \
               | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)
if [[ -z $API_CERT_END ]]; then
    record platform "Cluster Certs" "UNKNOWN" "could not read API server certificate from $API_HOSTPORT (is openssl installed?)"
else
    API_DAYS=$(( ($(date -d "$API_CERT_END" +%s) - $(date +%s)) / 86400 ))
    API_DATE=$(date -d "$API_CERT_END" +%d-%b-%Y)
    if   (( API_DAYS < 7 ));                        then API_ST=FAILED
    elif (( API_DAYS < APISERVER_CERT_WARN_DAYS )); then API_ST=DEGRADED
    else API_ST=HEALTHY; fi
    API_DETAIL="API server certificate expires in $API_DAYS days ($API_DATE)"
    [[ $API_ST != HEALTHY ]] && API_DETAIL+=" - renew: sudo kubeadm certs renew all (on each master)"
    record platform "Cluster Certs" "$API_ST" "$API_DETAIL"
fi

# Kubernetes version support
K8S_VERSIONS=$(jq -r '[.items[].status.nodeInfo.kubeletVersion] | unique | .[]' "$WORK/nodes.json" | sort -V)
K8S_OLDEST=$(head -1 <<<"$K8S_VERSIONS")
K8S_MINOR=$(sed -E 's/^v?([0-9]+\.[0-9]+).*/\1/' <<<"$K8S_OLDEST")
EOL_CACHE="$STATE_DIR/k8s-eol.json"
if [[ ! -s $EOL_CACHE || -n $(find "$EOL_CACHE" -mtime +7 2>/dev/null) ]]; then
    curl -fsS --max-time 10 https://endoflife.date/api/kubernetes.json -o "$EOL_CACHE.tmp" 2>/dev/null \
        && jq -e 'type=="array" and length > 0' "$EOL_CACHE.tmp" >/dev/null 2>&1 \
        && mv "$EOL_CACHE.tmp" "$EOL_CACHE"
    rm -f "$EOL_CACHE.tmp"
fi
read -r K8S_EOL K8S_LATEST <<<"$(jq -r --arg c "$K8S_MINOR" \
    'map(select(.cycle == $c))[0] // {} | "\(.eol // "") \(.latest // "")"' "$EOL_CACHE" 2>/dev/null)"
if [[ -z $K8S_EOL || $K8S_EOL == false || $K8S_EOL == null ]]; then
    K8S_EOL=$(tr ' ' '\n' <<<"$K8S_EOL_FALLBACK" | awk -F= -v c="$K8S_MINOR" '$1==c {print $2}')
    K8S_LATEST=""
fi
K8S_LIST=$(tr '\n' ' ' <<<"$K8S_VERSIONS"); K8S_LIST=${K8S_LIST% }
if [[ -z $K8S_EOL ]]; then
    record platform "K8s Version" "UNKNOWN" "$K8S_LIST - support end date not known for $K8S_MINOR"
else
    K8S_DAYS=$(( ($(date -d "$K8S_EOL" +%s) - $(date +%s)) / 86400 ))
    K8S_EOL_H=$(date -d "$K8S_EOL" +%d-%b-%Y)
    if   (( K8S_DAYS < 0 ));                 then K8S_ST=FAILED;   K8S_DETAIL="$K8S_LIST - OUT OF SUPPORT since $K8S_EOL_H"
    elif (( K8S_DAYS < K8S_EOL_WARN_DAYS )); then K8S_ST=DEGRADED; K8S_DETAIL="$K8S_LIST - support ends in $K8S_DAYS days ($K8S_EOL_H), plan upgrade"
    else K8S_ST=HEALTHY; K8S_DETAIL="$K8S_LIST - supported until $K8S_EOL_H"; fi
    [[ -n $K8S_LATEST && v$K8S_LATEST != "$K8S_OLDEST" ]] && K8S_DETAIL+=" · latest patch v$K8S_LATEST"
    if [[ -n ${K8S_UPGRADE_PLANNED:-} && $K8S_ST =~ ^(DEGRADED|FAILED)$ ]] && ! [[ $(date +%F) > ${K8S_UPGRADE_PLANNED_UNTIL:-9999-12-31} ]]; then
        K8S_DETAIL="$K8S_UPGRADE_PLANNED · $K8S_DETAIL"; K8S_ST=PLANNED
    fi
    record platform "K8s Version" "$K8S_ST" "$K8S_DETAIL"
fi

# Prometheus + memory/disk on every node
PROM_NS=${PROMETHEUS_SVC%%/*}; PROM_SP=${PROMETHEUS_SVC#*/}
prom_query() {
    local q; q=$(jq -rn --arg q "$1" '$q | @uri')
    k get --raw "/api/v1/namespaces/$PROM_NS/services/$PROM_SP/proxy/api/v1/query?query=$q"
}
PROM_OK=false; NODE_RES=""; REBOOT_MAP=""; RB_COUNT=""; RB_TILE_ST=DISABLED
if k get --raw "/api/v1/namespaces/$PROM_NS/services/$PROM_SP/proxy/-/ready" >/dev/null 2>&1; then
    PROM_OK=true
    MEM_JSON=$(prom_query '100 * (1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes) * on(instance) group_left(nodename) node_uname_info{job!="linux"}' 2>>"$WORK/errors.txt")
    DISK_JSON=$(prom_query 'max by (nodename, mountpoint) (100 * (1 - node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs|nsfs|ramfs|fuse.*",mountpoint!~"/var/lib/kubelet/.*|/run.*|/boot.*|/snap/.*"} / node_filesystem_size_bytes) * on(instance) group_left(nodename) node_uname_info{job!="linux"})' 2>>"$WORK/errors.txt")
    UP_JSON=$(prom_query 'up{job!="windows"}' 2>>"$WORK/errors.txt")
    NODE_RES=$(jq -rn --argjson m "${MEM_JSON:-{\}}" --argjson d "${DISK_JSON:-{\}}" \
        --argjson mw "$NODE_MEM_WARN" --argjson mc "$NODE_MEM_CRIT" --argjson dw "$NODE_DISK_WARN" --argjson dc "$NODE_DISK_CRIT" '
        (($m.data.result // []) | map({key: .metric.nodename, value: (.value[1] | tonumber)}) | from_entries) as $mem
        | (($d.data.result // []) | group_by(.metric.nodename)
            | map({key: .[0].metric.nodename,
                   value: (max_by(.value[1] | tonumber) | {mp: .metric.mountpoint, pct: (.value[1] | tonumber)})})
            | from_entries) as $disk
        | (($mem | keys) + ($disk | keys) | unique)[] as $n
        | ($mem[$n] // 0) as $mp | ($disk[$n].pct // 0) as $dp
        | [ $n, "\($mp | floor)%", ($disk[$n].mp // "-"), "\($dp | floor)%",
            (if $mp >= $mc or $dp >= $dc then "CRITICAL" elif $mp >= $mw or $dp >= $dw then "WARNING" else "OK" end) ]
        | @tsv')
    UP_TOTAL=$(jq '.data.result | length' <<<"${UP_JSON:-{\}}" 2>/dev/null || echo 0)
    UP_DOWN=$(jq -r '[.data.result[] | select(.value[1] == "0") | .metric.job] | unique | join(", ")' <<<"${UP_JSON:-{\}}" 2>/dev/null)
    if [[ -n $UP_DOWN ]]; then record platform "Prometheus" "DEGRADED" "$UP_TOTAL targets, some down: $UP_DOWN"
    else record platform "Prometheus" "HEALTHY" "all $UP_TOTAL scrape targets up"; fi

    if [[ -z $NODE_RES ]]; then
        record platform "Node Resources" "UNKNOWN" "no node-exporter data from Prometheus"
    else
        N_CRIT=$(awk -F'\t' '$5=="CRITICAL"' <<<"$NODE_RES" | wc -l)
        N_WARN=$(awk -F'\t' '$5=="WARNING"'  <<<"$NODE_RES" | wc -l)
        HOT=$(awk -F'\t' '$5!="OK" {printf "%s%s (mem %s, disk %s)", sep, $1, $2, $4; sep=", "}' <<<"$NODE_RES")
        if   (( N_CRIT > 0 )); then NR_ST=FAILED
        elif (( N_WARN > 0 )); then NR_ST=DEGRADED
        else NR_ST=HEALTHY; fi
        record platform "Node Resources" "$NR_ST" "${HOT:-all $(count "$NODE_RES") nodes below mem ${NODE_MEM_WARN}% / disk ${NODE_DISK_WARN}%}"
    fi

    # Which nodes need a reboot (node-reboot-check DaemonSet -> Pushgateway) and how long since each last booted
    RB_JSON=$(prom_query 'max by (node) (node_reboot_required)' 2>>"$WORK/errors.txt")
    RBS_JSON=$(prom_query 'max by (node) (node_reboot_required_since_seconds)' 2>>"$WORK/errors.txt")
    RBP_JSON=$(prom_query 'max by (node) (node_reboot_required_packages)' 2>>"$WORK/errors.txt")
    BOOT_JSON=$(prom_query 'max by (nodename) (node_boot_time_seconds * on(instance) group_left(nodename) node_uname_info{job!="linux"})' 2>>"$WORK/errors.txt")
    # REBOOT_MAP rows: node, reboot text, uptime, days the reboot has been waiting (-1 = not needed / no data)
    REBOOT_MAP=$(jq -rn --argjson r "${RB_JSON:-{\}}" --argjson s "${RBS_JSON:-{\}}" --argjson p "${RBP_JSON:-{\}}" --argjson b "${BOOT_JSON:-{\}}" '
        def m($x; $k): (($x.data.result // []) | map({key: .metric[$k], value: (.value[1] | tonumber)}) | from_entries);
        m($r; "node") as $R | m($s; "node") as $S | m($p; "node") as $P | m($b; "nodename") as $B | now as $now
        | (($R | keys) + ($B | keys) | unique)[] as $n
        | [ $n,
            (if $R[$n] == null then "no data" elif $R[$n] >= 1
               then "YES - since \(($S[$n] // $now) | strftime("%d %b")), \($P[$n] // 0 | floor) packages" else "no" end),
            (if $B[$n] then ($now - $B[$n]) as $u | (if $u < 172800 then "\(($u / 3600) | floor) hours" else "\(($u / 86400) | floor) days" end) else "-" end),
            (if ($R[$n] // 0) >= 1 then ((($now - ($S[$n] // $now)) / 86400) | floor) else -1 end) ]
        | @tsv' 2>>"$WORK/errors.txt")
    if [[ -z $(jq -r '.data.result[0] // empty' <<<"${RB_JSON:-{\}}" 2>/dev/null) ]]; then
        record platform "Node Reboots" "INFO" "no data yet - install node-reboot-check.yaml (kubectl apply) to see which nodes need a reboot"
    else
        RB_COUNT=$(awk -F'\t' '$4 >= 0' <<<"$REBOOT_MAP" | grep -c .)
        RB_DUE=$(awk -F'\t' -v g="$REBOOT_GRACE_DAYS" '$4 >= g { sub(/^YES - /, "", $2); printf "%s%s (%s)", sep, $1, $2; sep=", " }' <<<"$REBOOT_MAP")
        RB_NEW=$(awk -F'\t' -v g="$REBOOT_GRACE_DAYS" '$4 >= 0 && $4 < g { sub(/^YES - /, "", $2); printf "%s%s (%s)", sep, $1, $2; sep=", " }' <<<"$REBOOT_MAP")
        if [[ -n $RB_DUE ]]; then
            record platform "Node Reboots" "DEGRADED" "reboot needed: $RB_DUE${RB_NEW:+ · also pending: $RB_NEW}"; RB_TILE_ST=DEGRADED
        elif [[ -n $RB_NEW ]]; then
            record platform "Node Reboots" "INFO" "reboot pending (under ${REBOOT_GRACE_DAYS} days): $RB_NEW"; RB_TILE_ST=INFO
        else
            record platform "Node Reboots" "HEALTHY" "no node needs a reboot"; RB_TILE_ST=HEALTHY
        fi
    fi
else
    record platform "Prometheus" "FAILED" "not reachable at $PROMETHEUS_SVC"
    record platform "Node Resources" "UNKNOWN" "Prometheus unreachable - only this host's disk is checked"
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

# Split off acknowledged known issues (KNOWN_ISSUE_PODS)
KNOWN_RE=""
for kre in "${KNOWN_ISSUE_PODS[@]}"; do KNOWN_RE+="${KNOWN_RE:+|}$kre"; done
awk -F'\t' -v re="$KNOWN_RE" -v kf="$WORK/known-issues.tsv" -v af="$WORK/pod-issues-active.tsv" '
    BEGIN { OFS="\t"; printf "" > kf; printf "" > af }
    { if (re != "" && ($1 "/" $2) ~ ("^(" re ")$")) print > kf; else print > af }' "$WORK/pod-issues-raw.tsv"

# Failed pods belonging to the same Job are shown as ONE line per job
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

# Tracking key for new/resolved: namespace/pod, or namespace/job/<name> for grouped jobs
awk -F'\t' '{ n = $2; sub(/ \(.*$/, "", n); print $1 "/" n }' "$WORK/pod-issues.tsv" | sort -u > "$CURRENT_FAILED"
NEW_ISSUES=$(comm -13 "$PREVIOUS_FAILED" "$CURRENT_FAILED")
RESOLVED_ISSUES=$(comm -23 "$PREVIOUS_FAILED" "$CURRENT_FAILED")

# Containers that restarted in the last 24h (OOMKills etc.) - informational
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

# Ready vs desired replicas for one deployment/statefulset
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

# RabbitMQ - one line per namespace. Finds StatefulSets/Deployments whose name
# matches RABBIT_NAME_REGEX; desired replica count comes from the workload itself.
for rns in "${RABBIT_NAMESPACES[@]}"; do
    rlist=$(
        jq -r --arg ns "$rns" --arg re "$RABBIT_NAME_REGEX" '.items[] | select(.metadata.namespace==$ns and (.metadata.name | test($re))) | ["sts", .metadata.name] | @tsv' "$WORK/sts.json"
        jq -r --arg ns "$rns" --arg re "$RABBIT_NAME_REGEX" '.items[] | select(.metadata.namespace==$ns and (.metadata.name | test($re))) | ["deploy", .metadata.name] | @tsv' "$WORK/deploy.json"
    )
    if [[ -z $rlist ]]; then
        record service "RabbitMQ ($rns)" "MISSING" "no workload matching '$RABBIT_NAME_REGEX'"
        continue
    fi
    rstat=HEALTHY; rdetail=""
    while IFS=$'\t' read -r rkind rname; do
        [[ -z $rname ]] && continue
        rstat=$(worst "$rstat" "$(workload_status "$rkind" "$rns" "$rname")")
        rdetail+="${rdetail:+, }$rname $(workload_ready "$rkind" "$rns" "$rname")"
    done <<<"$rlist"
    record service "RabbitMQ ($rns)" "$rstat" "$rdetail"
done

# Longhorn: volume robustness + longhorn-system pods
if $LONGHORN_OK; then
    LONGHORN_VOLUME_ISSUES=$(jq -r '.items[] | select(.status.robustness | IN("degraded","faulted"))
        | [.metadata.name, .status.state, .status.robustness,
           (.status.kubernetesStatus.namespace // "-") + "/" + (.status.kubernetesStatus.pvcName // "-")] | @tsv' "$WORK/lhvol.json")
    if grep -q $'\tfaulted\t' <<<"$LONGHORN_VOLUME_ISSUES"; then LH=FAILED
    elif [[ -n $LONGHORN_VOLUME_ISSUES ]]; then LH=DEGRADED
    else LH=HEALTHY; fi
    LH=$(worst "$LH" "$(ns_pod_status longhorn-system)")
    LH_DETAIL=$( [[ -n $LONGHORN_VOLUME_ISSUES ]] && echo "$(count "$LONGHORN_VOLUME_ISSUES") volume issues")
    LH_EMPTY="No Longhorn volume issues"
else
    LONGHORN_VOLUME_ISSUES=""
    LH=UNKNOWN
    LH_DETAIL="could not query volumes"
    LH_EMPTY="Could not query volumes.longhorn.io"
fi
record service "Longhorn" "$LH" "$LH_DETAIL"

# Build agents - a running pod isn't enough: the agent must have registered with Azure DevOps,
# which it logs as "Listening for Jobs". (On 12 Oct pods were Running but stuck on "Access denied".)
BA_TOTAL=0; BA_OK=0; BA_ROWS=""
for bad in $(jq -r --arg ns "$BUILD_AGENT_NS" '.items[] | select(.metadata.namespace==$ns and (.spec.replicas // 1) > 0) | .metadata.name' "$WORK/deploy.json"); do
    BA_TOTAL=$((BA_TOTAL + 1))
    ba_ready=$(workload_ready deploy "$BUILD_AGENT_NS" "$bad"); ba_ready=${ba_ready% ready}
    ba_log=$(k logs -n "$BUILD_AGENT_NS" "deploy/$bad" --tail=-1 2>/dev/null)
    if grep -q "$BUILD_AGENT_OK_PATTERN" <<<"$ba_log"; then
        BA_OK=$((BA_OK + 1)); ba_state="Connected"
    else
        ba_last=$(grep -iE 'denied|unauthori|invalid|token|permission' <<<"$ba_log" | tail -1)
        [[ -z $ba_last ]] && ba_last=$(grep -iE 'error|fail|could not' <<<"$ba_log" | tail -1)
        ba_last=$(tr -s ' \t' ' ' <<<"$ba_last" | cut -c1-110)
        ba_state="NOT connected: ${ba_last:-no '$BUILD_AGENT_OK_PATTERN' in log}"
    fi
    BA_ROWS+=$(printf '%s\t%s\t%s' "$bad" "$ba_ready" "$ba_state")$'\n'
done
BA_ROWS=${BA_ROWS%$'\n'}
if   (( BA_TOTAL == 0 ));        then BA=MISSING
elif (( BA_OK == BA_TOTAL ));    then BA=HEALTHY
elif (( BA_OK > 0 ));            then BA=DEGRADED
else                                  BA=FAILED; fi
record service "Build Agents" "$BA" "$BA_OK/$BA_TOTAL agents connected to Azure DevOps"

record service "Ingress"        "$(ns_pod_status ingress-nginx)"
record service "Cert Manager"   "$(ns_pod_status cert-manager)"
record service "MetalLB"        "$(ns_pod_status metallb-system)"
# Grafana - the instance(s) people use: deployment ready + Grafana's own /api/health
for g in "${GRAFANA_DEPLOYMENTS[@]}"; do
    gns=${g%%/*}; gname=${g#*/}
    g_st=$(workload_status deploy "$gns" "$gname"); g_detail=""
    if [[ $g_st == HEALTHY ]]; then
        gport=$(jq -r --arg ns "$gns" --arg n "$gname" \
            '.items[] | select(.metadata.namespace==$ns and .metadata.name==$n) | .spec.ports[0].port' "$WORK/svc.json")
        if [[ -z $gport ]]; then
            g_st=UNKNOWN; g_detail="no service called $gname"
        elif g_h=$(k get --raw "/api/v1/namespaces/$gns/services/$gname:$gport/proxy/api/health" 2>/dev/null); then
            g_db=$(jq -r '.database // "?"' <<<"$g_h" 2>/dev/null)
            g_ver=$(jq -r '.version // ""' <<<"$g_h" 2>/dev/null)
            if [[ $g_db == ok ]]; then g_detail="web + database OK${g_ver:+ (v$g_ver)}"
            else g_st=DEGRADED; g_detail="health check: database=$g_db"; fi
        else
            g_st=DEGRADED; g_detail="web health check failed"
        fi
    fi
    record service "Grafana ($gname)" "$g_st" "$g_detail"
done
record service "Atlas Operator" "$(ns_pod_status atlas-operator)"

# Seq - auto-discovered instances. For each one:
#   replicas ready, pod restarts, /health via the API server service proxy,
#   and disk usage of $SEQ_DATA_PATH inside the running pod.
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

    # Pods selected by this workload: name, restarts, phase
    pods=$(jq -r --arg ns "$ns" --arg n "$name" --slurpfile w "$WORK/$kind.json" '
        ($w[0].items[] | select(.metadata.namespace==$ns and .metadata.name==$n) | .spec.selector.matchLabels // {}) as $sel
        | .items[] | select(.metadata.namespace==$ns and ($sel | length) > 0)
        | select(.metadata.labels as $l | $sel | to_entries | all(.value == ($l[.key] // null)))
        | [.metadata.name, ([.status.containerStatuses[]?.restartCount] | add // 0), .status.phase] | @tsv' "$WORK/pods.json")
    restarts=$(awk -F'\t' '{ s += $2 } END { print s + 0 }' <<<"$pods")
    runpod=$(awk -F'\t' '$3 == "Running" { print $1; exit }' <<<"$pods")

    # Service in front of the pods (prefer port named "ui", then 80, then first port)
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

    # Health endpoint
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

    # Disk usage of the Seq data path
    disk="-"; dstat=HEALTHY
    if [[ -n $runpod ]]; then
        use=$(timeout 30 kubectl exec -n "$ns" "$runpod" -- df -P "$SEQ_DATA_PATH" 2>/dev/null </dev/null | awk 'NR == 2 { print $5 }')
        if [[ -n $use ]]; then
            disk=$use; u=${use%\%}
            if   (( u >= 95 ));              then dstat=FAILED
            elif (( u >= DISK_THRESHOLD ));  then dstat=DEGRADED
            fi
        fi
    fi

    inst=$(worst "$(worst "$st" "$hstat")" "$dstat")
    SEQ_STATUS=$(worst "$SEQ_STATUS" "$inst")
    SEQ_ROWS+=$(printf '%s/%s\t%s\t%s\t%s\t%s\t%s' "$ns" "$name" "$ready" "$restarts" "$health" "$disk" "$inst")$'\n'
done 3<<<"$SEQ_INSTANCES"
SEQ_ROWS=${SEQ_ROWS%$'\n'}

if (( SEQ_COUNT == 0 )); then
    record service "Seq" "MISSING" "no workloads matching $SEQ_NAME_REGEX"
else
    record service "Seq" "$SEQ_STATUS" "$SEQ_COUNT instance(s)"
fi

RANCHER=$(workload_status deploy cattle-system cattle-cluster-agent)
[[ $RANCHER == HEALTHY ]] && RANCHER=$(ns_pod_status cattle-system)
record service "Rancher" "$RANCHER"

##############################################################################
# STORAGE, CERTIFICATES, DISK, EVENTS
##############################################################################

PVC_ISSUES=$(jq -r '.items[] | select(.status.phase != "Bound")
    | ["\(.metadata.namespace)/\(.metadata.name)", .status.phase, (.spec.storageClassName // "-")] | @tsv' "$WORK/pvc.json")

# Certificates are split into three groups so each one is listed exactly once:
#   CERT_BROKEN   - not ready, never issued, or expired within the last CERT_STALE_DAYS (needs fixing)
#   CERT_STALE    - expired more than CERT_STALE_DAYS ago (probably retired sites; tidy up)
#   CERT_EXPIRING - still valid and ready, but expiring within CERT_WARN_DAYS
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

if [[ -n $NODE_RES ]]; then
    DISK_ISSUES=""                                         # covered per node by Prometheus
    N_NODE_ALERTS=$(awk -F'\t' '$5 != "OK"' <<<"$NODE_RES" | wc -l)
else                                                       # fallback: this host only
    DISK_ISSUES=$(df -hP -x tmpfs -x devtmpfs -x overlay -x squashfs 2>/dev/null |
        awk -v t="$DISK_THRESHOLD" 'NR>1 { u=$5; sub("%","",u); if (u+0 >= t) print $1"\t"$2"\t"$3"\t"$4"\t"$5"\t"$6 }')
    N_NODE_ALERTS=$(count "$DISK_ISSUES")
fi

RABBIT_NS_JSON=$(printf '%s\n' "${RABBIT_NAMESPACES[@]}" | jq -R . | jq -sc .)
RABBIT_PODS=$(jq -r --argjson nss "$RABBIT_NS_JSON" --arg re "$RABBIT_NAME_REGEX" '.items[]
    | select((.metadata.namespace | IN($nss[])) and (.metadata.name | test($re)))
    | [.metadata.namespace, .metadata.name, .status.phase,
       "\([.status.containerStatuses[]? | select(.ready)] | length)/\(.status.containerStatuses // [] | length)",
       ([.status.containerStatuses[]?.restartCount] | add // 0)] | @tsv' "$WORK/pods.json")

MONITORING_ISSUES=$(awk -F'\t' '$1=="monitoring"' "$WORK/pod-issues.tsv")

WARNING_EVENTS=$(jq -r '
    [.items[] | . + {ts: (.lastTimestamp // .eventTime // .metadata.creationTimestamp)}]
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
N_DISK=$N_NODE_ALERTS
N_NEW=$(count "$NEW_ISSUES")
N_RESOLVED=$(count "$RESOLVED_ISSUES")

if (( PROBLEMS + FAILED + N_CERT_BAD + N_CERT_EXP + N_PVC + N_DISK == 0 )); then
    OVERALL="HEALTHY"
    SUBJECT="[$CLUSTER] Kubernetes Health - OK"
else
    OVERALL="ATTENTION REQUIRED"
    SUBJECT="[$CLUSTER] Kubernetes Health - ATTENTION REQUIRED ($FAILED problem pods, $PROBLEMS unhealthy components)"
fi

SUMMARY_TSV=$(printf '%s\t%s\n' \
    "Unhealthy components"    "$PROBLEMS" \
    "Problem pods"            "$FAILED ($N_NEW new, $N_RESOLVED resolved)" \
    "Certificates"            "$N_CERT_BAD broken, $N_CERT_EXP expiring within ${CERT_WARN_DAYS}d, $N_CERT_STALE long-expired (not counted)" \
    "PVCs not bound"          "$N_PVC" \
    "Node memory/disk alerts" "$N_DISK" \
    "Known issues"            "$N_KNOWN (not counted)")

##############################################################################
# REPORT BODY - shared by text and HTML
##############################################################################

# Versions: OS / kernel / containerd / kubelet per node, and the image version of each cluster component
VER_RAW=$(jq -r '.items[] | [ .metadata.name,
        (.status.nodeInfo.osImage // "?"),
        (.status.nodeInfo.kernelVersion // "?"),
        ((.status.nodeInfo.containerRuntimeVersion // "?") | sub("^containerd://"; "containerd ")),
        (.status.nodeInfo.kubeletVersion // "?") ] | @tsv' "$WORK/nodes.json" | sort)
VER_NEWEST=()                      # newest value of each column (2-5), compared with version sort
for c in 2 3 4 5; do VER_NEWEST+=("$(cut -f$c <<<"$VER_RAW" | sort -uV | tail -1)"); done
NODE_VERSIONS=$(awk -F'\t' -v OFS='\t' -v n2="${VER_NEWEST[0]}" -v n3="${VER_NEWEST[1]}" -v n4="${VER_NEWEST[2]}" -v n5="${VER_NEWEST[3]}" '
    NF { split("Ubuntu,kernel,containerd,kubelet", nm, ","); new[2] = n2; new[3] = n3; new[4] = n4; new[5] = n5
         d = ""; for (i = 2; i <= 5; i++) if ($i != new[i]) d = d (d == "" ? "" : ", ") nm[i-1]
         print $0, (d == "" ? "" : "behind: " d) }' <<<"$VER_RAW")
VER_BEHIND=()                      # "kernel: 5 of 11 nodes on 5.15.0-204-generic" for each column that differs
VER_NAMES=(Ubuntu kernel containerd kubelet)
for i in 0 1 2 3; do
    n_all=$(grep -c . <<<"$VER_RAW"); n_new=$(cut -f$((i + 2)) <<<"$VER_RAW" | grep -cxF -- "${VER_NEWEST[$i]}")
    (( n_new < n_all )) && VER_BEHIND[$i]="${VER_NAMES[$i]}: $n_new of $n_all nodes on ${VER_NEWEST[$i]}"
done

COMPONENT_TABLE=""; COMP_MIXED=""
for spec in "${COMPONENT_VERSIONS[@]}"; do
    IFS=';' read -r cname cns cpod cimg <<<"$spec"
    cver=$(jq -r --arg ns "$cns" --arg pod "$cpod" --arg img "$cimg" '
        def tag: sub("@sha256:.*$"; "") | (split("/") | last) as $l
                 | if ($l | contains(":")) then ($l | split(":") | last) else "latest" end;
        [ .items[] | select(.status.phase == "Running" and (.metadata.namespace | test($ns)) and (.metadata.name | test($pod)))
          | .spec.containers[] | select(.image | test($img)) | .image | tag ]
        | group_by(.) | map("\(.[0]) (\(length))") | join(", ")' "$WORK/pods.json" 2>/dev/null)
    if [[ -z $cver ]]; then COMPONENT_TABLE+="$cname"$'\t-\tnot found'$'\n'; continue; fi
    if [[ $cver == *", "* ]]; then COMPONENT_TABLE+="$cname"$'\t'"$cver"$'\tmixed'$'\n'; COMP_MIXED+="${COMP_MIXED:+, }$cname"
    else COMPONENT_TABLE+="$cname"$'\t'"${cver% (*}"$'\t'$'\n'; fi
done
COMPONENT_TABLE=${COMPONENT_TABLE%$'\n'}

VER_SUMMARY="${VER_NEWEST[0]} · kernel ${VER_NEWEST[1]} · ${VER_NEWEST[2]} · kubelet ${VER_NEWEST[3]}"
if [[ -n ${VER_BEHIND[3]:-}${VER_BEHIND[2]:-}${COMP_MIXED} ]]; then
    VER_ST=DEGRADED
    VER_DETAIL=$(printf '%s; ' ${VER_BEHIND[3]:+"${VER_BEHIND[3]}"} ${VER_BEHIND[2]:+"${VER_BEHIND[2]}"} ${COMP_MIXED:+"mixed: $COMP_MIXED"} ${VER_BEHIND[1]:+"${VER_BEHIND[1]}"} ${VER_BEHIND[0]:+"${VER_BEHIND[0]}"})
    VER_DETAIL=${VER_DETAIL%; }
elif [[ -n ${VER_BEHIND[1]:-}${VER_BEHIND[0]:-} ]]; then
    VER_ST=${VERSION_OS_DRIFT_STATUS:-INFO}
    VER_DETAIL=$(printf '%s; ' ${VER_BEHIND[1]:+"${VER_BEHIND[1]}"} ${VER_BEHIND[0]:+"${VER_BEHIND[0]}"}); VER_DETAIL="${VER_DETAIL%; } · components consistent"
else
    VER_ST=HEALTHY; VER_DETAIL="$VER_SUMMARY · components consistent"
fi
record platform "Versions" "$VER_ST" "$VER_DETAIL"

report_body() {
    out_status "Platform Health"   "$PLATFORM_TSV"
    out_status "Critical Services" "$SERVICE_TSV"

    out_table "New Issues Since Last Run"      "Pod" "$NEW_ISSUES"
    out_table "Resolved Issues Since Last Run" "Pod" "$RESOLVED_ISSUES"
    out_table "Active Pod Issues" $'Namespace\tPod\tReason\tReady\tRestarts\tAge' "$ACTIVE_ISSUES" "None" 3
    out_table "Known / Ignored Issues (KNOWN_ISSUE_PODS)" $'Namespace\tPod\tReason\tReady\tRestarts\tAge' "$KNOWN_ISSUES" "None"
    out_table "Container Restarts (last 24h)" $'Pod\tContainer\tReason\tExit code\tRestarts' "$RECENT_RESTARTS" "None" 3

    out_table "Deployment Issues"  $'Deployment\tReady\tAvailable\tUpdated' "$DEPLOYMENT_ISSUES"
    out_table "DaemonSet Issues"   $'DaemonSet\tReady\tUnavailable'         "$DAEMONSET_ISSUES"
    out_table "StatefulSet Issues" $'StatefulSet\tReady'                    "$STATEFULSET_ISSUES"

    out_table "Nodes"         "$NODE_HDR" "$NODE_LIST"
    out_table "Node Versions" $'Node\tUbuntu\tKernel\tContainer runtime\tKubelet\tNote' "$NODE_VERSIONS" "None" 6
    out_table "Component Versions" $'Component\tVersion\tNote' "$COMPONENT_TABLE" "None" 3
    out_table "Node Pressure" $'Node\tCondition'       "$NODE_PRESSURE" "None" 2
    out_table "Node Memory & Disk (all nodes, Prometheus)" $'Node\tMemory\tFullest disk\tDisk\tStatus' "$NODE_RES" "Prometheus data unavailable"
    out_pre   "Node Utilisation" "$TOP_NODES" "metrics-server unavailable"

    out_table "PVC Issues"             $'PVC\tPhase\tStorage class'         "$PVC_ISSUES"
    out_table "Longhorn Volume Issues" $'Volume\tState\tRobustness\tPVC'    "$LONGHORN_VOLUME_ISSUES" "$LH_EMPTY" 3

    out_table "Build Agents" $'Agent\tReady\tAzure DevOps' "$BA_ROWS" "No build agents found"
    out_table "Seq Instances" $'Instance\tReady\tRestarts\tHealth\tDisk ('"$SEQ_DATA_PATH"$')\tStatus' "$SEQ_ROWS" "No Seq instances found"
    out_table "RabbitMQ Pods"         $'Namespace\tPod\tPhase\tReady\tRestarts'                       "$RABBIT_PODS" "No RabbitMQ pods found"
    out_table "Monitoring Pod Issues" $'Namespace\tPod\tReason\tReady\tRestarts\tAge'      "$MONITORING_ISSUES" "None" 3

    out_table "Certificates Needing Attention"                 $'Certificate\tReason\tStatus\tMessage' "$CERT_BROKEN"   "$CERT_EMPTY" 3
    out_table "Certificates Expiring in $CERT_WARN_DAYS Days"      $'Certificate\tExpires\tExpiry date'      "$CERT_EXPIRING" "$CERT_EMPTY" 2
    out_table "Long-Expired Certificates (over $CERT_STALE_DAYS days, probably retired sites)" \
                                                                  $'Certificate\tExpired\tOn'               "$CERT_STALE"    "None"

    [[ -z $NODE_RES ]] && out_table "Disk Usage Over ${DISK_THRESHOLD}% (this host only)" $'Filesystem\tSize\tUsed\tAvail\tUse%\tMount' "$DISK_ISSUES" "None" 5

    out_pre "Top CPU Pods"    "$TOP_CPU" "metrics-server unavailable"
    out_pre "Top Memory Pods" "$TOP_MEM" "metrics-server unavailable"

    out_table "Latest Warning Events" $'Time (UTC)\tNamespace\tObject\tReason\tMessage' "$WARNING_EVENTS"

    [[ -n $ERRORS ]] && out_pre "Collection Errors" "$ERRORS"
    return 0
}

# Plain-text version
# Number tiles at the top of the email (name, value, status -> colour)
tile_st() { [[ $1 =~ ^[0-9]+$ ]] || { echo DISABLED; return; }; (( $1 > 0 )) && echo "${2:-FAILED}" || echo HEALTHY; }
TILES_TSV=$(printf '%s\t%s\t%s\n' \
    "Unhealthy components" "$PROBLEMS"                       "$(tile_st "$PROBLEMS")" \
    "Problem pods"         "$FAILED"                         "$(tile_st "$FAILED")" \
    "Certificates to fix"  "$((N_CERT_BAD + N_CERT_EXP))"    "$(tile_st $((N_CERT_BAD + N_CERT_EXP)) DEGRADED)" \
    "PVCs not bound"       "$N_PVC"                          "$(tile_st "$N_PVC")" \
    "Node mem/disk alerts" "$N_DISK"                         "$(tile_st "$N_DISK" DEGRADED)" \
    "Nodes needing reboot" "${RB_COUNT:--}"                  "${RB_TILE_ST:-DISABLED}")

# Nodes table: add Reboot needed and Uptime when the reboot data is there
NODE_HDR=$'Node\tStatus\tKubelet'
if [[ -n ${REBOOT_MAP:-} ]]; then
    NODE_LIST=$(awk -F'\t' -v OFS='\t' 'NR==FNR { r[$1]=$2; u[$1]=$3; next } NF { print $0, ($1 in r ? r[$1] : "-"), ($1 in u ? u[$1] : "-") }' \
        <(printf '%s\n' "$REBOOT_MAP") <(printf '%s\n' "$NODE_LIST"))
    NODE_HDR=$'Node\tStatus\tKubelet\tReboot needed\tUptime'
fi

{
    FMT=text
    echo "======================================================"
    echo " Kubernetes Health Summary - $CLUSTER"
    echo " $RUN_DATE"
    echo "======================================================"
    echo
    echo "STATUS: $OVERALL"
    [[ $OVERALL != HEALTHY ]] && printf '%s\n' "$SUMMARY_TSV" | text_cols | sed 's/^/  /'
    report_body
} > "$REPORT_TXT"

# HTML version
{
    FMT=html
    if [[ $OVERALL == HEALTHY ]]; then
        html_open "$(colour_for HEALTHY)" "Kubernetes Health: OK" "$CLUSTER · $RUN_DATE"
        out_tiles "$TILES_TSV"
    else
        html_open "$(colour_for FAILED)" "Kubernetes Health: ATTENTION REQUIRED" "$CLUSTER · $RUN_DATE"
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
send_report "$SUBJECT"

# --- publish results to Prometheus for the Grafana dashboards ---
[[ -n ${EB_AGE:-} ]] && metric cabi_health_etcd_backup_age_seconds "$(awk -v h="$EB_AGE" 'BEGIN{print h*3600}')"
metric cabi_health_etcd_db_used_percent "${E_PCT:-}"
metric cabi_health_k8s_support_days_left "${K8S_DAYS:-}"
metric cabi_health_build_agents_connected "${BA_OK:-}"
metric cabi_health_build_agents_total "${BA_TOTAL:-}"
metric cabi_health_problems "${PROBLEMS:-}"
metric cabi_health_overall_healthy "$([[ ${OVERALL:-} == HEALTHY ]] && echo 1 || echo 0)"
metric cabi_health_nodes_reboot_required "${RB_COUNT:-}"
push_metrics || true
[[ $OVERALL == HEALTHY ]] && exit 0 || exit 1

#!/usr/bin/env bash
# NOC morning digest: one email to IT Operations each weekday with
#   1. Status by area      - every NOC area, alerts firing, worst severity (same areas as the NOC wall screen)
#   2. Alerts firing now   - every non-security warning/critical alert, NEW = started in the last 24h (Alertmanager)
#   3. Overnight           - alerts that fired in the last 24h and have since cleared (Prometheus history)
#   4. Key numbers         - websites, Kubernetes, Windows, network, storage, backups, helpdesk - change since yesterday
#   5. Server and laptop estate - worklist counts, change over 7 days
#   6. Monitoring feeds    - every collector, how long since it last reported
# Security is left out (it has its own SOC digest). Read-only: queries Prometheus and Alertmanager, changes nothing.
# Runs as CronJob monitoring/noc-digest at 07:50 Mon-Fri (UK time).
# Test:  ./noc-digest.sh --dry-run          (prints a text version, writes the HTML to /tmp/noc-digest.html)
#        DIGEST_TO=you@cabi.org ./noc-digest.sh   (send to one person only)
set -uo pipefail
MODE=${1:-}
PROM=${PROM_URL:-http://prom-stack-kube-prometheus-prometheus.monitoring.svc:9090}
AM=${ALERTMANAGER_URL:-http://prom-stack-kube-prometheus-alertmanager.monitoring.svc:9093}
SMTP=${SMTP_URL:-smtp://10.10.5.163:25}; FROM=${DIGEST_FROM:-backup@cabi.org}
TO=${DIGEST_TO:-s.evans@cabi.org,s.steele@cabi.org,m.sharma@cabi.org}
G=${GRAFANA_PUBLIC_URL:-https://internal-grafana.cabi.org}
RUNBOOK=${RUNBOOK_URL:-https://claude.ai/artifact/CDstj72Qhyew2cRnBStPYJ}
SECURITY_RECEIVERS=${SECURITY_RECEIVERS:-security-email,security-digest}
FONT='font-family:Arial,Helvetica,sans-serif'
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
NOW=$(date +%s); DAY=$(TZ=Europe/London date '+%A %d %B %Y')
FAIL=0

# ---------- helpers (same as the SOC digest)
esc() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' <<<"$1"; }
q() { local t=${2:-$NOW}
  curl -sf --noproxy "*" --max-time 25 -G "$PROM/api/v1/query" --data-urlencode "query=$1" --data-urlencode "time=$t" | jq -c '.data.result // []' 2>/dev/null || echo ""; }
qv() { local r; r=$(q "$1" "${2:-}"); [ -n "$r" ] || { echo ""; return; }
  jq -r 'if length>0 then (.[0].value[1] | tonumber | if . == (.|floor) then floor else (.*10|round/10) end) else "" end' <<<"$r"; }
human_age() { local s=${1%.*}; if [ "$s" -lt 3600 ]; then echo "$((s/60))m"; elif [ "$s" -lt 172800 ]; then echo "$((s/3600))h"; else echo "$((s/86400)) days"; fi; }
TILE_STYLE="$FONT;padding:8px 10px;border:1px solid #ddd;text-align:center;vertical-align:top"
TABLE="$FONT;border-collapse:collapse;width:100%;font-size:12px"
rag() { local v=$1 a=$2 r=$3 d=$4; [ -z "$v" ] && { echo grey; return; }
  if [ "$d" = up ]; then awk -v v="$v" -v a="$a" -v r="$r" 'BEGIN{print (v<r)?"red":(v<a)?"amber":"green"}'
  else awk -v v="$v" -v a="$a" -v r="$r" 'BEGIN{print (v>=r)?"red":(v>=a)?"amber":"green"}'; fi; }
bg() { case $1 in red) echo "#c0392b";; amber) echo "#e67e22";; green) echo "#27ae60";; *) echo "#95a5a6";; esac; }
delta() { local n=$1 p=$2 d=$3 lbl=$4
  [ -z "$n" ] || [ -z "$p" ] && { echo "<span style=\"color:#999\">no history</span>"; return; }
  awk -v n="$n" -v p="$p" -v d="$d" -v l="$lbl" 'BEGIN{x=n-p; if (x==0) {printf "<span style=\"color:#999\">no change %s</span>", l; exit}
    worse = (d=="up") ? (x<0) : (x>0); c = worse ? "#c0392b" : "#27ae60"; a = (x>0) ? "&#9650;" : "&#9660;"; ax=(x<0)?-x:x
    if (ax != int(ax)) ax=sprintf("%.1f",ax); printf "<span style=\"color:%s\">%s %s %s</span>", c, a, ax, l}'; }
tile() { # tile NAME VALUE COLOUR DASH UNIT DELTAHTML
  printf '<td style="%s;background:%s;color:#fff"><a href="%s/d/%s" style="color:#fff;text-decoration:none"><div style="font-size:11px">%s</div><div style="font-size:24px;font-weight:bold;line-height:30px">%s%s</div></a><div style="background:#fff;border-radius:3px;padding:1px 3px;font-size:10px">%s</div></td>\n' \
    "$TILE_STYLE" "$(bg "$3")" "$G" "$4" "$(esc "$1")" "${2:-no data}" "${2:+$5}" "$6"; }
tiles() { # tiles SPEC LOOKBACK LABEL OUTFILE -> 5-per-row table; echoes "nred namber"
  local spec=$1 back=$2 lbl=$3 out=$4 i=0 nr=0 na=0
  echo "<table cellspacing=\"4\" style=\"$FONT;border-collapse:separate;width:100%;table-layout:fixed;font-size:12px\"><tr>" > "$out"
  while IFS=';' read -r name expr a r d dash unit; do
    [ -n "$name" ] || continue
    local v p c; v=$(qv "$expr"); p=$(qv "$expr" $((NOW-back))); c=$(rag "$v" "$a" "$r" "$d")
    [ "$c" = red ] && nr=$((nr+1)); [ "$c" = amber ] && na=$((na+1)); [ -z "$v" ] && FAIL=$((FAIL+1))
    [ $i -gt 0 ] && [ $((i%5)) -eq 0 ] && echo '</tr><tr>' >> "$out"
    tile "$name" "$v" "$c" "$dash" "$unit" "$(delta "$v" "$p" "$d" "$lbl")" >> "$out"; i=$((i+1))
  done <<<"$spec"
  while [ $((i%5)) -ne 0 ]; do echo '<td></td>' >> "$out"; i=$((i+1)); done
  echo '</tr></table>' >> "$out"; echo "$nr $na"; }

# ---------- 1. Status by area (colour = worst severity firing, value = alerts firing)
AREAS='Kubernetes;cabi-k8s-health
AKS;cabi-aks-health
Websites;cabi-uptimerobot
Windows;cabi-windows
Storage & VMware;cabi-vmware
Network;cabi-network-hq
Backups;cabi-backups
Helpdesk;cabi-freshservice
Monitoring feeds;cabi-alerts
Other;cabi-alerts'
echo "<table cellspacing=\"4\" style=\"$FONT;border-collapse:separate;width:100%;table-layout:fixed;font-size:12px\"><tr>" > "$T/areas.html"; i=0; AR=0; AA=0
while IFS=';' read -r area dash; do
  [ -n "$area" ] || continue
  n=$(qv "count(cabi:noc_alerts{area=\"$area\",severity=~\"critical|warning\"}) or vector(0)"); s=$(qv "max(cabi:noc_alerts:severity{area=\"$area\"}) or vector(0)")
  p=$(qv "count(cabi:noc_alerts{area=\"$area\",severity=~\"critical|warning\"}) or vector(0)" $((NOW-86400)))
  case "$s" in 2) c=red; AR=$((AR+1));; 1) c=amber; AA=$((AA+1));; 0) c=green;; *) c=grey; FAIL=$((FAIL+1));; esac
  [ $i -gt 0 ] && [ $((i%5)) -eq 0 ] && echo '</tr><tr>' >> "$T/areas.html"
  lbl=$([ "$c" = green ] && echo "OK" || echo "firing"); tile "$area" "$n" "$c" "$dash" "" "$(delta "$n" "$p" down "since yesterday")" >> "$T/areas.html"; i=$((i+1))
done <<<"$AREAS"
echo '</tr></table>' >> "$T/areas.html"

# ---------- 2. Alerts firing now (everything except security)
if curl -sf --noproxy "*" --max-time 30 "$AM/api/v2/alerts?active=true&silenced=false&inhibited=false" -o "$T/alerts.json"; then
  jq --arg r "$SECURITY_RECEIVERS" --argjson now "$NOW" '
    ($r | split(",")) as $rs
    | [ .[] | select((any(.receivers[]?.name; IN($rs[])) or .labels.team == "security") | not)
        | select(.labels.severity == "warning" or .labels.severity == "critical")
        | select(.labels.alertname != "Watchdog" and .labels.alertname != "InfoInhibitor")
        | . as $a | ($a.labels) as $l
        | { name: $l.alertname, sev: $l.severity,
            where: ($l.hostname // $l.host // $l.server // $l.dc // $l.switch // $l.site // $l.repo // $l.job_name // $l.node // $l.persistentvolumeclaim // $l.pod //
                    (($l.instance // "") | sub("^https?://"; "") | sub(":[0-9]+$"; "") | select(. != "")) // $l.namespace // $l.name // "-"),
            what: ($a.annotations.summary // $a.annotations.message // ""), desc: ($a.annotations.description // ""),
            age: ($now - ($a.startsAt | sub("\\.[0-9]+"; "") | fromdateiso8601)) } ]
    | sort_by(.sev != "critical", .name, -.age)' "$T/alerts.json" > "$T/list.json"
  jq -r --arg t "$TABLE" '
    def esc: tostring | gsub("&";"&amp;") | gsub("<";"&lt;") | gsub(">";"&gt;");
    def age: if . < 3600 then "\((./60)|floor)m" elif . < 172800 then "\((./3600)|floor)h" else "\((./86400)|floor) days" end;
    if length == 0 then "<p style=\"color:#27ae60\">Nothing firing.</p>" else
    "<table cellspacing=\"0\" style=\"\($t);table-layout:fixed\"><col style=\"width:95px\"><col style=\"width:190px\"><col style=\"width:150px\"><col><col style=\"width:60px\">",
    (.[] | "<tr style=\"vertical-align:top\"><td style=\"padding:4px 6px;border-bottom:1px solid #eee\"><span style=\"color:#fff;background:\(if .sev=="critical" then "#c0392b" else "#e67e22" end);padding:1px 5px;border-radius:3px;font-size:10px\">\(.sev|ascii_upcase)</span>\(if .age < 86400 then " <b style=\"color:#1f6feb;font-size:10px\">NEW</b>" else "" end)</td><td style=\"padding:4px 6px;border-bottom:1px solid #eee\">\(.name|esc)</td><td style=\"padding:4px 6px;border-bottom:1px solid #eee\"><b>\(.where|esc)</b></td><td style=\"padding:4px 6px;border-bottom:1px solid #eee\">\(.what|esc)\(if .desc != "" then "<br><span style=\"color:#777\">\(.desc|esc)</span>" else "" end)</td><td style=\"padding:4px 6px;border-bottom:1px solid #eee;color:#555\">\(.age|age)</td></tr>"),
    "</table>" end' "$T/list.json" > "$T/alerts.html"
  NA=$(jq length "$T/list.json"); NAC=$(jq '[.[]|select(.sev=="critical")]|length' "$T/list.json"); NAN=$(jq '[.[]|select(.age<86400)]|length' "$T/list.json")
else
  echo '<p style="color:#c0392b"><b>Could not read Alertmanager</b> - check the NOC dashboard directly.</p>' > "$T/alerts.html"; NA="?"; NAC="?"; NAN="?"; FAIL=$((FAIL+1))
fi

# ---------- 3. Overnight: fired in the last 24h, cleared now
NS='area!="Security"'
r1=$(q "max by (alertname, area) (max_over_time(cabi:noc_alerts:severity{$NS}[24h])) unless on (alertname) cabi:noc_alerts")
r2=$(q "count_over_time((max by (alertname) (cabi:noc_alerts{$NS}))[24h:5m]) * 5 / 60")
if [ -n "$r1" ] && [ "$(jq length <<<"$r1")" -gt 0 ]; then
  jq -rn --argjson a "$r1" --argjson h "${r2:-[]}" --arg t "$TABLE" '
    def esc: tostring | gsub("&";"&amp;") | gsub("<";"&lt;") | gsub(">";"&gt;");
    ($h | map({key: .metric.alertname, value: (.value[1]|tonumber)}) | from_entries) as $hrs
    | ($a | map({area: .metric.area, name: .metric.alertname, sev: (.value[1]|tonumber), hrs: ($hrs[.metric.alertname] // 0)}) | sort_by(-.sev, -.hrs)) as $rows
    | "<table cellspacing=\"0\" style=\"\($t)\"><tr style=\"background:#f2f2f2;text-align:left\"><th style=\"padding:4px 6px\">Worst</th><th style=\"padding:4px 6px\">Area</th><th style=\"padding:4px 6px\">Alert</th><th style=\"padding:4px 6px\">Hours firing (24h)</th></tr>",
      ($rows[] | "<tr><td style=\"padding:4px 6px;border-bottom:1px solid #eee\"><span style=\"color:\(if .sev==2 then "#c0392b" elif .sev==1 then "#e67e22" else "#555" end);font-weight:bold\">\(if .sev==2 then "CRITICAL" elif .sev==1 then "WARNING" else "info" end)</span></td><td style=\"padding:4px 6px;border-bottom:1px solid #eee\">\(.area|esc)</td><td style=\"padding:4px 6px;border-bottom:1px solid #eee\">\(.name|esc)</td><td style=\"padding:4px 6px;border-bottom:1px solid #eee;color:#555\">\(.hrs*10|round/10)</td></tr>"),
      "</table><p style=\"font-size:11px;color:#777\">These have cleared, but check anything critical or long-running happened as expected (planned work, backups, reboots).</p>"' > "$T/overnight.html"
  NOV=$(jq length <<<"$r1")
else echo '<p style="color:#27ae60">Nothing fired and cleared overnight.</p>' > "$T/overnight.html"; NOV=0; fi

# ---------- 4. Key numbers (since yesterday)   name;expr;amber;red;direction;dashboard;unit
KEY='Websites down (blackbox);count(probe_success == 0) or vector(0);1;1;down;cabi-overview;
Kubernetes nodes not ready;count(kube_node_status_condition{condition="Ready",status="true"} == 0) or vector(0);1;1;down;cabi-k8s-health;
Pods not running;count(max by (namespace, pod) (kube_pod_status_phase{phase=~"Pending|Failed|Unknown"}) == 1) or vector(0);1;10;down;cabi-k8s-health;
Windows servers not reporting;count(up{job="windows"} == 0) or vector(0);1;5;down;cabi-windows;
FortiSwitches offline;count(fortigate_switch_up{job="fortigate"} == 0) or vector(0);1;1;down;cabi-network-hq;
Site VPNs down;count(fortigate_ipsec_tunnel_up{job="fortigate"} == 0) or vector(0);1;1;down;cabi-network-hq;
ME5 SAN pool used;max(cabi:me5_pool_used:percent);85;95;down;cabi-vmware;%
Oldest AWS backup (hours);max((time() - max by (region, volume_id) (aws_ebs_snapshot_latest_timestamp{job="aws"})) / 3600 and on (region, volume_id) max by (region, volume_id) (aws_ebs_volume_info{job="aws",backup_tag!=""}));26;50;down;cabi-backups;h
Open helpdesk tickets;count(freshservice_open_ticket) or vector(0);100000;100000;down;cabi-freshservice;
Feeds silent over 1 hour;count((time() - max by (job) (push_time_seconds{job!~"nessus|laptops|servers|"})) > 3600) or vector(0);1;3;down;cabi-noc;'
read -r KRED KAMB <<<"$(tiles "$KEY" 86400 "since yesterday" "$T/key.html")"
# ---------- 5. Estate (week on week)
ESTATE='Servers not monitored;max(server_required_agent{agent="Monitoring",state="missing"}) or vector(0);1;5;down;cabi-servers111;
Server monitoring down;max(server_required_agent{agent="Monitoring",state="silent"}) or vector(0);1;5;down;cabi-servers111;
Server updates missing;max(server_missing_updates_total) or vector(0);1;20;down;cabi-servers111;
Server P1 actions;max(server_by_priority{priority="P1"}) or vector(0);1;10;down;cabi-servers111;
Servers powered off;max(server_devices{status="Powered off"}) or vector(0);1;10;down;cabi-servers111;
Laptop P1 actions;max(laptop_helpdesk_laptops_by_priority{priority="P1"}) or vector(0);1;10;down;cabi-laptops;
Laptops not seen 90 days+;sum(laptop_devices{class="laptop",status="Dormant"}) or vector(0);1;25;down;cabi-laptops;
Laptops past replacement age;max(laptop_active_replace_overdue) or vector(0);1;50;down;cabi-laptops;
Auto-fix needs a person;sum(server_autofix_servers{result=~"failed|manual"}) or vector(0);1;5;down;cabi-servers111;
Auto-fix queued;sum(server_autofix_servers{result="queued"}) or vector(0);100000;100000;down;cabi-servers111;'
read -r ERED EAMB <<<"$(tiles "$ESTATE" 604800 "in 7 days" "$T/estate.html")"

# ---------- 6. Monitoring feeds
r=$(q 'max by (job) (time() - push_time_seconds{job!=""})')
if [ -n "$r" ]; then
  jq -r --arg t "$TABLE" '
    def age: if . < 3600 then "\((./60)|floor)m" elif . < 172800 then "\((./3600)|floor)h" else "\((./86400)|floor) days" end;
    def slow: test("^(nessus|laptops|servers|eol|workplan|kev|k8scve)");
    map({job: .metric.job, s: (.value[1]|tonumber)}) | sort_by(-.s)
    | "<table cellspacing=\"0\" style=\"\($t);width:auto\"><tr style=\"background:#f2f2f2;text-align:left\"><th style=\"padding:4px 8px\">Feed</th><th style=\"padding:4px 8px\">Last data</th></tr>",
      (.[] | (if (.job|slow) then (if .s > 172800 then "#c0392b" elif .s > 43200 then "#e67e22" else "#27ae60" end) else (if .s > 3600 then "#c0392b" elif .s > 1200 then "#e67e22" else "#27ae60" end) end) as $c
        | "<tr><td style=\"padding:3px 8px;border-bottom:1px solid #eee\">\(.job)</td><td style=\"padding:3px 8px;border-bottom:1px solid #eee;color:\($c);font-weight:bold\">\(.s|age) ago</td></tr>"),
      "</table><p style=\"font-size:11px;color:#777\">Red = stale (over 1 hour; over 2 days for daily feeds such as Nessus and the estate). A stale feed means that system'"'"'s numbers above are out of date.</p>"' <<<"$r" > "$T/feeds.html"
  FDOWN=$(jq '[.[] | select((.metric.job|test("^(nessus|laptops|servers|eol|workplan|kev|k8scve)")|not) and (.value[1]|tonumber) > 3600)] | length' <<<"$r")
else echo '<p style="color:#c0392b">Could not read the feed list from Prometheus.</p>' > "$T/feeds.html"; FDOWN="?"; FAIL=$((FAIL+1)); fi

# ---------- assemble
if [ "$AR" -gt 0 ] || [ "$NAC" != "0" ] || [ "$KRED" -gt 0 ]; then STATUS="ACTION NEEDED"; SC="#c0392b"
elif [ "$AA" -gt 0 ] || [ "$KAMB" -gt 0 ] || [ "$FDOWN" != "0" ] || [ "$NA" != "0" ]; then STATUS="CHECK"; SC="#e67e22"
else STATUS="ALL CLEAR"; SC="#27ae60"; fi
SUBJ="[NOC] Morning check - $STATUS - $NA alerts ($NAC critical, $NAN new), $NOV cleared overnight - $DAY"
H="<div style=\"$FONT;margin:18px 0 4px;font-size:15px;font-weight:bold;border-bottom:2px solid #1f3864;padding-bottom:2px\">"
{
  echo "<div style=\"$FONT;font-size:13px;color:#222;max-width:950px\">"
  echo "<div style=\"border-left:6px solid $SC;padding:6px 12px\"><div style=\"font-size:18px;font-weight:bold\">NOC morning check - <span style=\"color:$SC\">$STATUS</span></div>"
  echo "<div style=\"color:#555\">$DAY &middot; <b>$NA</b> alerts firing (<b>$NAC</b> critical, <b>$NAN</b> new in 24h) &middot; <b>$NOV</b> cleared overnight &middot; <b>$KRED</b> red key numbers &middot; <b>$FDOWN</b> feeds stale</div></div>"
  echo "<p style=\"font-size:12px;color:#555;margin:8px 0\">Work top to bottom: red areas and critical alerts first, then anything new, then the overnight list. Acknowledge what you pick up (silence it in Alertmanager) so it shows blue on the NOC. Click any number to open its dashboard. Security is in the separate SOC digest.</p>"
  echo "${H}1. Status by area</div>"; cat "$T/areas.html"
  echo "${H}2. Alerts firing now</div>"; cat "$T/alerts.html"
  echo "${H}3. Fired overnight and cleared</div>"; cat "$T/overnight.html"
  echo "${H}4. Key numbers (since yesterday)</div>"; cat "$T/key.html"
  echo "${H}5. Server and laptop estate (week on week)</div>"; cat "$T/estate.html"
  echo "${H}6. Monitoring feeds</div>"; cat "$T/feeds.html"
  echo "<p style=\"margin-top:16px\"><a href=\"$G/d/cabi-noc\" style=\"background:#1f6feb;color:#fff;padding:6px 12px;border-radius:4px;text-decoration:none\">Open the NOC dashboard</a> &nbsp; <a href=\"$G/d/cabi-overview\">Service Health Overview</a> &middot; <a href=\"$G/d/cabi-backups\">Backups</a> &middot; <a href=\"$G/d/cabi-servers111\">Server Estate</a> &middot; <a href=\"$G/d/cabi-alerts\">All alerts</a></p>"
  echo "<p style=\"color:#888;font-size:11px;border-top:1px solid #ddd;padding-top:6px\">Sent every weekday at 07:50 by CronJob monitoring/noc-digest. Silenced (acknowledged) alerts are not listed. Critical alerts are also emailed straight away. What each alert means: <a href=\"$RUNBOOK\">CABI alert runbook</a>.</p></div>"
} > "$T/body.html"

if [ "$MODE" = "--dry-run" ]; then
  cp "$T/body.html" /tmp/noc-digest.html
  echo "== To: $TO"; echo "== Subject: $SUBJ"
  sed 's/<\/tr>/\n/g; s/<\/div>/\n/g; s/<[^>]*>/ /g; s/&middot;/-/g; s/&#9650;/+/g; s/&#9660;/-/g; s/&amp;/\&/g; s/  */ /g' "$T/body.html" | grep -v '^ *$' | head -150
  echo "== HTML written to /tmp/noc-digest.html ($FAIL queries returned no data)"; exit 0
fi
{ printf 'From: CABI NOC <%s>\nTo: %s\nSubject: %s\nMIME-Version: 1.0\nContent-Type: text/html; charset=UTF-8\nContent-Transfer-Encoding: base64\n\n' "$FROM" "$TO" "$SUBJ"; base64 -w 76 "$T/body.html"; } > "$T/mail.eml"
RCPT=(); IFS=',' read -r -a R <<<"$TO"; for x in "${R[@]}"; do RCPT+=(--mail-rcpt "$x"); done
if curl -s --crlf --noproxy "*" --max-time 60 --url "$SMTP" --mail-from "$FROM" "${RCPT[@]}" -T "$T/mail.eml"; then
  echo "NOC digest sent: $STATUS ($NA alerts, $NOV cleared overnight, $FAIL queries with no data)"
else echo "$(date -u +%FT%T) ERROR: sending NOC digest failed" >&2; exit 1; fi

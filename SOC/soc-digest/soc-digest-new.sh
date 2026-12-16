#!/usr/bin/env bash
# SOC morning digest: one email to the security team each weekday with
#   Today's top 3        - critical alerts, red numbers, new alerts, feeds down - in that order
#   1. Needs a person    - what needs a person, with the change since yesterday (Prometheus)
#   2. Executive team    - failed sign-ins for the 11 exec accounts (Entra ID + AD)
#   2b. Global admins    - the same for every account holding Global Administrator (list looked up each run)
#   3. Security alerts   - grouped by alert; "New or changed" = not firing this time yesterday, then "Ongoing".
#                          Alerts whose detail is already in section 2 or 5 are listed once in a short line instead.
#   4. Overnight         - security alerts that fired in the last 24h and have since cleared, with where
#   5. Work queues       - Defender incidents, Trend workbench, risky users, malware, password spray, FAZ, EOL+KEV hosts
#   6. Posture           - Mondays only: Secure Score, endpoint/server security gaps, change over 7 days
#   7. Feeds             - only security feeds that are down or late, plus a count of the rest
# 2026-12-16: top 3, grouped alerts, new-vs-ongoing, overnight section, posture on Mondays, feeds show problems only.
#             Risky users count medium/high only; FortiAnalyzer counts what was NOT blocked (blocked shown as context);
#             the Defender "high" queue is high EXPOSURE (risk is the separate tile).
# Read-only: queries Prometheus and Alertmanager, changes nothing. Always sends (an empty digest = the check is clean).
# Runs as CronJob monitoring/soc-digest at 07:55 Mon-Fri (UK time).
# Test:  ./soc-digest.sh --dry-run          (prints a text version, writes the HTML to /tmp/soc-digest.html)
#        DIGEST_TO=you@cabi.org ./soc-digest.sh   (send to one person only)
set -uo pipefail
MODE=${1:-}
PROM=${PROM_URL:-http://prom-stack-kube-prometheus-prometheus.monitoring.svc:9090}
AM=${ALERTMANAGER_URL:-http://prom-stack-kube-prometheus-alertmanager.monitoring.svc:9093}
SMTP=${SMTP_URL:-smtp://10.10.5.163:25}; FROM=${DIGEST_FROM:-backup@cabi.org}
TO=${DIGEST_TO:-s.evans@cabi.org,s.steele@cabi.org,j.brown@cabi.org,k.duffy@cabi.org}
G=${GRAFANA_PUBLIC_URL:-https://internal-grafana.cabi.org}
RUNBOOK=${RUNBOOK_URL:-https://claude.ai/artifact/CDstj72Qhyew2cRnBStPYJ}
RECEIVERS=${SECURITY_RECEIVERS:-security-email,security-digest}
QMAX=${QUEUE_ROWS:-10}
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
NOW=$(date +%s); DAY=$(TZ=Europe/London date '+%A %d %B %Y')
FAIL=0

# ---------- helpers
esc() { sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g' <<<"$1"; }
q() {   # q EXPR [UNIXTIME] -> raw JSON result array ("" on error)
  local t=${2:-$NOW}
  curl -sf --noproxy "*" --max-time 25 -G "$PROM/api/v1/query" --data-urlencode "query=$1" --data-urlencode "time=$t" \
    | jq -c '.data.result // []' 2>/dev/null || echo ""
}
qv() {  # qv EXPR [UNIXTIME] -> first value, or "" when no data / error
  local r; r=$(q "$1" "${2:-}"); [ -n "$r" ] || { echo ""; return; }
  jq -r 'if length>0 then (.[0].value[1] | tonumber | if . == (.|floor) then floor else (.*10|round/10) end) else "" end' <<<"$r"
}
human_age() { local s=${1%.*}; if [ "$s" -lt 3600 ]; then echo "$((s/60))m"; elif [ "$s" -lt 172800 ]; then echo "$((s/3600))h"; else echo "$((s/86400)) days"; fi; }
TILE_STYLE='padding:8px 10px;border:1px solid #ddd;text-align:center;vertical-align:top'
# colour for a value: higher_is_worse amber red  (or lower_is_worse for scores)
rag() { # rag VALUE AMBER RED DIR -> green|amber|red|grey
  local v=$1 a=$2 r=$3 d=$4
  [ -z "$v" ] && { echo grey; return; }
  if [ "$d" = up ]; then awk -v v="$v" -v a="$a" -v r="$r" 'BEGIN{print (v<r)?"red":(v<a)?"amber":"green"}'
  else awk -v v="$v" -v a="$a" -v r="$r" 'BEGIN{print (v>=r)?"red":(v>=a)?"amber":"green"}'; fi
}
bg() { case $1 in red) echo "#c0392b";; amber) echo "#e67e22";; green) echo "#27ae60";; *) echo "#95a5a6";; esac; }
delta() { # delta NOW THEN DIR -> html snippet "▲ 3 since yesterday"
  local n=$1 p=$2 d=$3 lbl=$4
  [ -z "$n" ] || [ -z "$p" ] && { echo "<span style=\"color:#999\">no history</span>"; return; }
  awk -v n="$n" -v p="$p" -v d="$d" -v l="$lbl" 'BEGIN{x=n-p; if (x==0) {printf "<span style=\"color:#999\">no change %s</span>", l; exit}
    worse = (d=="up") ? (x<0) : (x>0); c = worse ? "#c0392b" : "#27ae60"; a = (x>0) ? "&#9650;" : "&#9660;"; ax=(x<0)?-x:x
    if (ax != int(ax)) ax=sprintf("%.1f",ax); printf "<span style=\"color:%s\">%s %s %s</span>", c, a, ax, l}'
}

SLOW=${SLOW_FEEDS:-nessus|laptops|servers|eol|workplan|kev|k8scve|aks-changes|azure-cost|azure-la|certs_domains|upgrade-readiness}
WHERE='def where: (.hostname // .host // .user // .account // .device // .machine // .server // .ip // .dc // .site // .policy // .name //
        ((.instance // "") | sub("^https?://"; "") | sub(":[0-9]+$"; "") | select(. != "")) // .namespace // "-");
  def esc: tostring | gsub("&";"&amp;") | gsub("<";"&lt;") | gsub(">";"&gt;");
  def age: if . < 3600 then "\((./60)|floor)m" elif . < 172800 then "\((./3600)|floor)h" else "\((./86400)|floor) days" end;
  def places: unique | if length > 8 then (.[:8] | join(", ")) + " +\(length - 8) more" else join(", ") end;
  def few: map(select(. != "-")) | unique | if length == 0 then "" elif length > 3 then " - " + (.[:3] | join(", ")) + " +\(length-3) more" else " - " + join(", ") end;
  # alerts whose detail is already shown in another section of this digest
  def covered: if test("^ExecTeam") then "2. Executive team" elif test("^GlobalAdmin") then "2b. Global administrators" elif test("^MsHighSeverityIncident|^MsIncident") then "5. Work queues - Defender incidents"
               elif test("^NessusEolHost") then "5. Work queues - EOL hosts" elif test("^MsRiskyUser") then "5. Work queues - Risky users (medium/high)" else "" end;'

# ---------- 1. Today's numbers (needs a person)
# name ; expr ; amber ; red ; direction(down=higher is worse, up=lower is worse) | dashboard | unit
NEEDS='Defender incidents (high/critical);sum(ms_incidents_open{severity=~"high|critical"}) or vector(0);1;1;down;cabi-hub-soc?dtab=microsoft;
Trend alerts open (high/critical);sum(tv1_alerts_open{severity=~"high|critical"}) or vector(0);1;1;down;cabi-hub-soc?dtab=endpoints;
FortiAnalyzer high/critical NOT blocked 24h;count(faz_alert_recent{severity=~"(?i)high|critical",subject!~"(?i).*block.*"}) or vector(0);1;5;down;cabi-hub-soc?dtab=network-threats;
FortiAnalyzer attacks blocked 24h (context);count(faz_alert_recent{severity=~"(?i)high|critical",subject=~"(?i).*block.*"}) or vector(0);100000;100000;down;cabi-hub-soc?dtab=network-threats;
Risky users - medium/high (Entra ID);count(ms_risky_user_updated_timestamp{level=~"(?i)medium|high"}) or vector(0);1;1;down;cabi-hub-soc?dtab=microsoft;
Malware detections 30d;max(ems_detections_30d) or vector(0);1;5;down;cabi-hub-soc?dtab=endpoints;
High-risk machines (Defender);sum(ms_mde_machines_by_risk{risk="high"}) or vector(0);1;1;down;cabi-hub-soc?dtab=microsoft;
Exec team failed sign-ins 24h;sum(login_exec_failures_24h{job="logins"});1;5;down;cabi-hub-soc?dtab=identity;
Exec team MFA failed / blocked 24h;sum(login_exec_risky_24h{job="logins"});1;1;down;cabi-hub-soc?dtab=identity;
Global admin failed sign-ins 24h;sum(login_admin_failures_24h{job="logins"}) or vector(0);1;5;down;cabi-hub-soc?dtab=identity;
Global admin MFA failed / blocked 24h;sum(login_admin_risky_24h{job="logins"}) or vector(0);1;1;down;cabi-hub-soc?dtab=identity;
Password-spray IPs 24h;count(login_ip_distinct_users_24h{job="logins",source="Entra ID"} >= 10) or vector(0);1;1;down;cabi-hub-soc?dtab=identity;
AD lockouts 24h;sum(increase(addc_auth_failures_total{job="ad-dc",type="lockout"}[24h]));1;20;down;cabi-hub-soc?dtab=identity;
Firewall admin login failures 24h;sum(login_failures_24h{job="logins",source="FortiGate",category="Firewall admin login"}) or vector(0);1;10;down;cabi-hub-soc?dtab=identity;
EOL hosts with exploited vulns;count(count by (host) (nessus_finding{kev="1"}) and on (host) count by (host) (nessus_finding{eol="1"})) or vector(0);1;1;down;cabi-hub-soc?dtab=vulnerabilities;'
# ---------- 4. Posture (weekly view)
POSTURE='Microsoft Secure Score;max(ms_secure_score_percent);70;50;up;cabi-hub-soc?dtab=microsoft;%
Defender exposure score;max(ms_mde_exposure_score);30;70;down;cabi-hub-soc?dtab=microsoft;
FortiClient endpoints with problems;max(ems_endpoints_with_problems) or vector(0);1;25;down;cabi-hub-soc?dtab=endpoints;
Trend endpoints with problems;max(tv1_endpoints_with_problems) or vector(0);1;25;down;cabi-hub-soc?dtab=endpoints;
Laptops missing Trend or FortiClient;sum(laptop_required_agent{agent=~"Trend|FortiClient",state="missing"}) or vector(0);1;10;down;cabi-hub-service?dtab=estate;
Laptops on unsupported Windows;sum(laptop_os_compliance{state=~"Windows 10|Feature update out of support"}) or vector(0);1;20;down;cabi-hub-service?dtab=estate;
Laptops 2+ months behind on updates;sum(laptop_os_compliance{state="Cumulative updates 2+ months behind"}) or vector(0);1;20;down;cabi-hub-service?dtab=estate;
Servers with updates over 14 days;max(server_os_compliance{state="Updates over 14 days"}) or vector(0);1;5;down;cabi-hub-service?dtab=estate;
Leavers still holding a laptop;max(laptop_issue_devices{issue=~"User.s AD account disabled.*"}) or vector(0);1;5;down;cabi-hub-service?dtab=estate;'

tiles() { # tiles SPEC LOOKBACK_SECONDS LABEL OUTFILE -> writes a 5-per-row tile table; echoes "nred namber"
  local spec=$1 back=$2 lbl=$3 out=$4 i=0 nr=0 na=0
  echo '<table cellspacing="4" style="font-family:Arial,Helvetica,sans-serif;border-collapse:separate;width:100%;table-layout:fixed;font-size:12px"><tr>' > "$out"
  while IFS=';' read -r name expr a r d dash unit; do
    [ -n "$name" ] || continue
    local v p c
    v=$(qv "$expr"); p=$(qv "$expr" $((NOW-back))); c=$(rag "$v" "$a" "$r" "$d")
    [ "$c" = red ] && { nr=$((nr+1)); echo "$name: $v$unit" >> "$out.red"; }; [ "$c" = amber ] && na=$((na+1))
    [ -z "$v" ] && FAIL=$((FAIL+1))
    [ $i -gt 0 ] && [ $((i%5)) -eq 0 ] && echo '</tr><tr>' >> "$out"
    printf '<td style="%s;background:%s;color:#fff"><a href="%s/d/%s" style="color:#fff;text-decoration:none"><div style="font-size:11px">%s</div><div style="font-size:24px;font-weight:bold;line-height:30px">%s%s</div></a><div style="background:#fff;border-radius:3px;padding:1px 3px;font-size:10px">%s</div></td>\n' \
      "$TILE_STYLE" "$(bg "$c")" "$G" "$dash" "$(esc "$name")" "${v:-no data}" "${v:+$unit}" "$(delta "$v" "$p" "$d" "$lbl")" >> "$out"
    i=$((i+1))
  done <<<"$spec"
  while [ $((i%5)) -ne 0 ]; do echo '<td></td>' >> "$out"; i=$((i+1)); done
  echo '</tr></table>' >> "$out"
  echo "$nr $na"
}
read -r NRED NAMB <<<"$(tiles "$NEEDS" 86400 "since yesterday" "$T/needs.html")"
POSTURE_DAY=0
if [ "$(TZ=Europe/London date +%u)" = 1 ] || [ "${POSTURE_DAILY:-0}" = 1 ]; then
  POSTURE_DAY=1; read -r PRED PAMB <<<"$(tiles "$POSTURE" 604800 "in 7 days" "$T/posture.html")"
fi

# ---------- 3. Security alerts (Alertmanager), grouped; New = not firing on that thing this time yesterday
YA=$(q 'ALERTS{alertstate="firing"}' $((NOW-86400)))
if curl -sf --noproxy "*" --max-time 30 "$AM/api/v2/alerts?active=true&silenced=false&inhibited=false" -o "$T/alerts.json"; then
  jq --arg r "$RECEIVERS" --argjson now "$NOW" --argjson y "${YA:-null}" "$WHERE"'
    ($r | split(",")) as $rs
    | (if $y == null then null else ([$y[] | .metric | "\(.alertname)|\(where)"] | map({key: ., value: true}) | from_entries) end) as $yk
    | [ .[] | select(any(.receivers[]?.name; IN($rs[])) or .labels.team == "security")
        | select(.labels.severity == "warning" or .labels.severity == "critical")
        | . as $a | ($a.labels) as $l
        | { name: $l.alertname, sev: $l.severity, where: ($l | where),
            what: ($a.annotations.summary // $a.annotations.message // ""), desc: ($a.annotations.description // ""),
            age: ($now - ($a.startsAt | sub("\\.[0-9]+"; "") | fromdateiso8601)) } ]
    | map(. + {new: (if $yk == null then .age < 86400 else ($yk["\(.name)|\(.where)"] | not) end), see: (.name | covered)})
    | sort_by(.sev != "critical", .name, -.age)' "$T/alerts.json" > "$T/list.json"
  jq '[group_by([(.new | not), .name])[] | {name: .[0].name, new: .[0].new, see: .[0].see, n: length,
        sev: (if any(.sev == "critical") then "critical" else "warning" end),
        wheres: [.[].where], whats: ([.[].what] | unique), desc: .[0].desc, age: (map(.age) | max)}]
      | sort_by(.sev != "critical", .name)' "$T/list.json" > "$T/groups.json"
  jq -r --arg hist "$([ -n "$YA" ] && echo yes || echo no)" "$WHERE"'
    def td: "padding:4px 6px;border-bottom:1px solid #eee";
    def tbl: "<table cellspacing=\"0\" style=\"border-collapse:collapse;width:100%;font-size:12px;table-layout:fixed\"><col style=\"width:80px\"><col style=\"width:190px\"><col style=\"width:170px\"><col><col style=\"width:55px\">";
    def badge: "<span style=\"color:#fff;background:\(if .sev=="critical" then "#c0392b" else "#e67e22" end);padding:1px 5px;border-radius:3px;font-size:10px\">\(.sev|ascii_upcase)</span>";
    def summaries($max): (if (.whats|length) > $max then .whats[:$max] + ["+\((.whats|length) - $max) more"] else .whats end) | map(esc) | join("<br>");
    def row($full): "<tr style=\"vertical-align:top\"><td style=\"\(td)\">\(badge)</td><td style=\"\(td)\">\(.name|esc)\(if .n > 1 then " <span style=\"color:#777\">x\(.n)</span>" else "" end)</td><td style=\"\(td)\">\(if $full then "<b>\(.wheres|places|esc)</b>" else (.wheres|places|esc) end)</td><td style=\"\(td)\(if $full then "" else ";color:#777" end)\">\(if $full then summaries(6) + (if .desc != "" then "<br><span style=\"color:#777\">\(.desc|esc)</span>" else "" end) else summaries(2) end)</td><td style=\"\(td);color:#555\">\(.age|age)</td></tr>";
    (map(select(.see == ""))) as $own | (map(select(.see != ""))) as $elsewhere
    | ($own | map(select(.new))) as $new | ($own | map(select(.new | not))) as $old
    | if length == 0 then "<p style=\"color:#27ae60\">No security alerts firing.</p>" else
      "<div style=\"font-weight:bold;margin:6px 0 2px\">New or changed since yesterday (\($new | map(.n) | add // 0))</div>",
      (if ($new|length) == 0 then "<p style=\"color:#27ae60;margin:2px 0\">Nothing new.</p>" else tbl, ($new[] | row(true)), "</table>" end),
      "<div style=\"font-weight:bold;margin:10px 0 2px\">Ongoing - already firing yesterday (\($old | map(.n) | add // 0))</div>",
      (if ($old|length) == 0 then "<p style=\"color:#27ae60;margin:2px 0\">Nothing ongoing.</p>" else tbl, ($old[] | row(false)), "</table>" end),
      (if ($elsewhere|length) > 0 then "<p style=\"font-size:12px;margin:8px 0 2px\"><b>Also firing - detail in the sections named:</b> " +
         ([$elsewhere | group_by(.name)[] | "<span style=\"color:\(if any(.sev == "critical") then "#c0392b" else "#e67e22" end);font-weight:bold\">\(.[0].name|esc)</span>\(if any(.new) then " <b style=\"color:#1f6feb;font-size:10px\">NEW</b>" else "" end) (\(.[0].see|esc))"] | join(" &middot; ")) + "</p>" else "" end),
      (if $hist == "no" then "<p style=\"font-size:11px;color:#777\">Could not read yesterday'"'"'s alerts, so New = started in the last 24 hours.</p>" else "" end)
    end' "$T/groups.json" > "$T/alerts.html"
  NA=$(jq length "$T/list.json"); NAC=$(jq '[.[]|select(.sev=="critical")]|length' "$T/list.json"); NAN=$(jq '[.[]|select(.new)]|length' "$T/list.json")
else
  echo '<p style="color:#c0392b"><b>Could not read Alertmanager</b> - check the Alerts dashboard directly.</p>' > "$T/alerts.html"; NA="?"; NAC="?"; NAN="?"; FAIL=$((FAIL+1)); echo '[]' > "$T/groups.json"
fi

# ---------- 4. Overnight: security alerts that fired in the last 24h and have cleared, with where
r1=$(q 'max_over_time(cabi:noc_alerts:severity{area="Security"}[24h]) unless on (alertname) cabi:noc_alerts')
r2=$(q 'count_over_time((max by (alertname) (cabi:noc_alerts{area="Security"}))[24h:5m]) * 5 / 60')
if [ -n "$r1" ] && [ "$(jq length <<<"$r1")" -gt 0 ]; then
  jq -rn --argjson a "$r1" --argjson h "${r2:-[]}" "$WHERE"'
    def td: "padding:4px 6px;border-bottom:1px solid #eee";
    ($h | map({key: .metric.alertname, value: (.value[1]|tonumber)}) | from_entries) as $hrs
    | ($a | group_by(.metric.alertname) | map({name: .[0].metric.alertname, sev: (map(.value[1]|tonumber) | max),
          wheres: [.[].metric | where | select(. != "-")], hrs: ($hrs[.[0].metric.alertname] // 0)}) | sort_by(-.sev, -.hrs)) as $rows
    | "<table cellspacing=\"0\" style=\"border-collapse:collapse;width:100%;font-size:12px\"><tr style=\"background:#f2f2f2;text-align:left\"><th style=\"padding:4px 6px\">Worst</th><th style=\"padding:4px 6px\">Alert</th><th style=\"padding:4px 6px\">Where</th><th style=\"padding:4px 6px\">Hours firing (24h)</th></tr>",
      ($rows[] | "<tr style=\"vertical-align:top\"><td style=\"\(td)\"><span style=\"color:\(if .sev==2 then "#c0392b" elif .sev==1 then "#e67e22" else "#555" end);font-weight:bold\">\(if .sev==2 then "CRITICAL" elif .sev==1 then "WARNING" else "info" end)</span></td><td style=\"\(td)\">\(.name|esc)</td><td style=\"\(td)\"><b>\(if (.wheres|length) == 0 then "-" else (.wheres|places|esc) end)</b></td><td style=\"\(td);color:#555\">\(.hrs*10|round/10)</td></tr>"),
      "</table><p style=\"font-size:11px;color:#777\">Cleared now - check anything critical was expected (a test, a known user, planned work).</p>"' > "$T/overnight.html"
  NOV=$(jq '[.[].metric.alertname] | unique | length' <<<"$r1")
else echo '<p style="color:#27ae60">No security alerts fired and cleared overnight.</p>' > "$T/overnight.html"; NOV=0; fi

# ---------- 3. Work queues
# title | expr | value kind (age = seconds since, num = count) | value header | label columns (key:Header,...) | link label | dashboard
QUEUES='Defender incidents (open)|time() - ms_incident_open_created_timestamp|age|Age|severity:Severity,name:Incident,status:Status,assigned:Assigned|url|cabi-hub-soc?dtab=microsoft
Trend Vision One workbench (open)|time() - tv1_alert{status="Open"}|age|Age|severity:Severity,score:Score,model:Alert,hosts:Hosts,accounts:Accounts|link|cabi-hub-soc?dtab=endpoints
Risky users - medium/high (Entra ID; low risk is on the dashboard)|time() - ms_risky_user_updated_timestamp{level=~"(?i)medium|high"}|age|Updated|level:Risk,user:User,state:State||cabi-hub-soc?dtab=microsoft
FortiAnalyzer high / critical NOT blocked (24h; blocked ones are on the dashboard)|time() - faz_alert_recent{subject!~"(?i).*block.*"}|age|Age|severity:Severity,subject:Alert,device:Device,endpoint:Endpoint,user:User||cabi-hub-soc?dtab=network-threats
Malware detections (last 7 days)|(time() - ems_detection_timestamp) < 604800|age|Age|hostname:Endpoint,user:User,threat:Threat,action:Action||cabi-hub-soc?dtab=endpoints
Password-spray IPs (10+ accounts tried, 24h)|login_ip_distinct_users_24h{job="logins",source="Entra ID"} >= 10|num|Accounts tried|ip:IP,country:Country||cabi-hub-soc?dtab=identity
High-exposure machines (Defender)|time() - ms_mde_machine_high_last_seen_timestamp|age|Last seen|machine:Machine,os:OS,risk:Risk,exposure:Exposure||cabi-hub-soc?dtab=microsoft
EOL hosts with known-exploited vulnerabilities|count by (host) (nessus_finding{kev="1"} and on (host) (count by (host) (nessus_finding{eol="1"}) > 0))|num|KEV findings|host:Host||cabi-hub-soc?dtab=vulnerabilities'
: > "$T/queues.html"; QEMPTY=""
while IFS='|' read -r title expr kind vh cols linkl dash; do
  [ -n "$title" ] || continue
  r=$(q "$expr"); [ -n "$r" ] || r='[]'
  n=$(jq length <<<"$r")
  if [ "$n" -eq 0 ]; then QEMPTY="${QEMPTY:+$QEMPTY, }$title"; continue; fi
  jq -r --arg title "$title" --arg kind "$kind" --arg vh "$vh" --arg cols "$cols" --arg linkl "$linkl" --arg url "$G/d/$dash" --argjson max "$QMAX" '
    def esc: tostring | gsub("&";"&amp;") | gsub("<";"&lt;") | gsub(">";"&gt;");
    def age: if . < 3600 then "\((./60)|floor)m" elif . < 172800 then "\((./3600)|floor)h" else "\((./86400)|floor) days" end;
    def rank: ascii_downcase | {"critical":0,"high":1,"confirmedcompromised":1,"medium":2,"low":3}[.] // 4;
    ($cols | split(",") | map(split(":"))) as $c
    | map(. + {v: (.value[1]|tonumber), r: ((.metric.severity // .metric.level // .metric.risk // "") | rank)})
    | (if $kind == "age" then sort_by(.r, .v) else sort_by(.r, -.v) end) as $rows
    | "<div style=\"margin:14px 0 4px;font-weight:bold;font-size:14px\">\($title|esc) <span style=\"font-weight:normal;color:#777\">(\($rows|length))</span> &nbsp;<a href=\"\($url)\" style=\"font-size:12px;font-weight:normal\">dashboard</a></div>",
      "<table cellspacing=\"0\" style=\"font-family:Arial,Helvetica,sans-serif;border-collapse:collapse;width:100%;font-size:12px\"><tr style=\"background:#f2f2f2;text-align:left\">",
      ($c[] | "<th style=\"padding:4px 6px\">\(.[1]|esc)</th>"), "<th style=\"padding:4px 6px;white-space:nowrap\">\($vh|esc)</th></tr>",
      ($rows[:$max][] | . as $row | "<tr style=\"vertical-align:top\">" +
        ([ $c | to_entries[] | .key as $i | .value[0] as $k | ($row.metric[$k] // "") as $val
           | "<td style=\"padding:4px 6px;border-bottom:1px solid #eee\">" +
             (if ($k == "severity" or $k == "level" or $k == "risk") and $val != "" then
                "<span style=\"color:\(if ($val|rank) <= 1 then "#c0392b" elif ($val|rank) == 2 then "#e67e22" else "#555" end);font-weight:bold\">\($val|esc)</span>"
              elif ($k == "name" or $k == "model") and $linkl != "" and (($row.metric[$linkl] // "") != "") then "<a href=\"\($row.metric[$linkl]|esc)\">\($val|esc)</a>"
              else ($val|esc) end) + "</td>" ] | join("")) +
        "<td style=\"padding:4px 6px;border-bottom:1px solid #eee;white-space:nowrap;color:#555\">\(if $kind=="age" then ($row.v|age) else ($row.v|floor|tostring) end)</td></tr>"),
      "</table>",
      (if ($rows|length) > $max then "<div style=\"font-size:11px;color:#777\">+\(($rows|length) - $max) more - <a href=\"\($url)\">open the dashboard</a></div>" else empty end)' <<<"$r" >> "$T/queues.html"
done <<<"$QUEUES"
[ -s "$T/queues.html" ] || echo '<p style="color:#27ae60">All work queues are empty.</p>' > "$T/queues.html"
[ -n "$QEMPTY" ] && echo "<p style=\"font-size:11px;color:#27ae60\">Empty: $(esc "$QEMPTY").</p>" >> "$T/queues.html"

# ---------- 2. Executive team sign-ins (added Dec 2026) - from the failed-logins collector (job="logins", Entra ID) + AD domain controllers
EXEC_RE='(?i)(|.*[^a-z.])(a[.]robinson|c[.]mcnamara|d[.]elger|d[.]croft|g[.]pitts|l[.]kimutai|l[.]copsey|p[.]ombonyo|s[.]brannan|s[.]holmes|u[.]kuhlmann)(|@.*)'
# signin_section PREFIX NOUN AD_REGEX OUTFILE NODATA_TEXT  (PREFIX exec = login_exec_*, admin = login_admin_*)
signin_section() {
local PFX=$1 NOUN=$2 ADRE=$3 OUT=$4 NODATA=$5
: > "$OUT"
XF=$(q "login_${PFX}_failures_24h{job=\"logins\"}"); XR=$(q "login_${PFX}_risky_24h{job=\"logins\"}"); XI=$(q "login_${PFX}_ips_24h{job=\"logins\"}")
XC=$(q "login_${PFX}_countries_24h{job=\"logins\"}"); XL=$(q "login_${PFX}_last_failure_timestamp{job=\"logins\"}")
XRE=$(q "login_${PFX}_recent_failure{job=\"logins\"}"); XAD='[]'; [ -n "$ADRE" ] && XAD=$(q "addc_recent_failed_logons{job=\"ad-dc\",account=~\"$ADRE\"}")
for v in XF XR XI XC XL XRE XAD; do [ -n "${!v}" ] || printf -v "$v" '%s' '[]'; done
if [ "$(jq length <<<"$XF")" -eq 0 ]; then
  echo "<p style=\"color:#c0392b\"><b>No $NOUN data</b> - $NODATA</p>" > "$OUT"; FAIL=$((FAIL+1))
else
  jq -r --argjson r "$XR" --argjson i "$XI" --argjson c "$XC" --argjson l "$XL" --argjson re "$XRE" --argjson ad "$XAD" --arg url "$G/d/cabi-hub-soc?dtab=identity" --arg noun "$NOUN" '
    def esc: tostring | gsub("&";"&amp;") | gsub("<";"&lt;") | gsub(">";"&gt;");
    def val($a; $u): ([$a[] | select(.metric.user == $u) | .value[1] | tonumber] | first) // 0;
    def when: floor | strflocaltime("%a %d %b %H:%M");
    def risky: test("MFA failed|Blocked by|Locked out|External security");
    def td: "<td style=\"padding:4px 6px;border-bottom:1px solid #eee\">";
    [ .[] | .metric as $m | {name: $m.name, user: $m.user, f: (.value[1]|tonumber), r: val($r; $m.user), ips: val($i; $m.user), cc: val($c; $m.user), last: val($l; $m.user)} ] as $all
    | ($all | map(select(.f > 0)) | sort_by(-.r, -.f)) as $hit
    | ($all | map(select(.f == 0)) | map(.name) | sort) as $clean
    | (if ($hit|length) == 0 and ($ad|length) == 0 then
         "<p style=\"color:#27ae60\"><b>No failed sign-ins</b> for the \($all|length) \($noun) accounts in the last 24 hours.</p>"
       else
         "<p style=\"margin:4px 0;font-size:12px;color:#555\"><b>\($hit|length)</b> of \($all|length) \($noun) accounts had failed Entra ID sign-ins in the last 24 hours. A one-off typo from a known country is normal; <b style=\"color:#c0392b\">MFA failed / blocked</b>, several IPs or an unfamiliar country is not - contact the person. <a href=\"\($url)\">Failed logins dashboard</a></p>",
         (if ($hit|length) > 0 then
           "<table cellspacing=\"0\" style=\"border-collapse:collapse;width:100%;font-size:12px\"><tr style=\"background:#f2f2f2;text-align:left\"><th style=\"padding:4px 6px\">Name</th><th style=\"padding:4px 6px\">Account</th><th style=\"padding:4px 6px\">Failures 24h</th><th style=\"padding:4px 6px\">MFA failed / blocked</th><th style=\"padding:4px 6px\">Source IPs</th><th style=\"padding:4px 6px\">Countries</th><th style=\"padding:4px 6px\">Last failure</th></tr>",
           ($hit[] | "<tr style=\"vertical-align:top\">\(td)<b>\(.name|esc)</b></td>\(td)\(.user|esc)</td>\(td)<span style=\"color:#fff;background:#e67e22;padding:1px 6px;border-radius:3px;font-weight:bold\">\(.f)</span></td>\(td)\(if .r > 0 then "<span style=\"color:#fff;background:#c0392b;padding:1px 6px;border-radius:3px;font-weight:bold\">\(.r)</span>" else "0" end)</td>\(td)\(.ips)</td>\(td)\(.cc)</td>\(td)\(if .last > 0 then (.last|when) else "-" end)</td></tr>"),
           "</table>",
           "<div style=\"margin:10px 0 4px;font-weight:bold\">Most recent failures</div>",
           "<table cellspacing=\"0\" style=\"border-collapse:collapse;width:100%;font-size:12px\"><tr style=\"background:#f2f2f2;text-align:left\"><th style=\"padding:4px 6px\">When</th><th style=\"padding:4px 6px\">Name</th><th style=\"padding:4px 6px\">Type</th><th style=\"padding:4px 6px\">App</th><th style=\"padding:4px 6px\">IP</th><th style=\"padding:4px 6px\">Country</th><th style=\"padding:4px 6px\">Reason</th></tr>",
           ($re | map(.metric + {t: (.value[1]|tonumber)}) | sort_by(-.t) | .[:15][] |
             "<tr style=\"vertical-align:top\">\(td)\(.t|when)</td>\(td)\(.name|esc)</td>\(td)\(if (.category|risky) then "<b style=\"color:#c0392b\">\(.category|esc)</b>" else (.category|esc) end)</td>\(td)\(.app|esc)</td>\(td)\(.ip|esc)</td>\(td)\(.country|esc)</td>\(td)<span style=\"color:#555\">\(.reason|esc)</span></td></tr>"),
           "</table>"
          else empty end),
         (if ($ad|length) > 0 then
           "<div style=\"margin:10px 0 4px;font-weight:bold\">Failed Windows (AD) logons - domain controllers</div>",
           "<table cellspacing=\"0\" style=\"border-collapse:collapse;width:100%;font-size:12px\"><tr style=\"background:#f2f2f2;text-align:left\"><th style=\"padding:4px 6px\">Account</th><th style=\"padding:4px 6px\">Source</th><th style=\"padding:4px 6px\">DC</th><th style=\"padding:4px 6px\">Failures</th></tr>",
           ($ad | sort_by(-(.value[1]|tonumber))[] | "<tr>\(td)\(.metric.account // "" | esc)</td>\(td)\(.metric.source_ip // "" | esc)</td>\(td)\(.metric.dc // "" | esc)</td>\(td)\(.value[1]|tonumber|floor)</td></tr>"),
           "</table>"
          else empty end),
         (if ($clean|length) > 0 then "<p style=\"font-size:11px;color:#27ae60;margin-top:6px\">No failures: \($clean | map(esc) | join(", ")).</p>" else empty end)
       end)' <<<"$XF" > "$OUT" || { echo "<p style=\"color:#c0392b\">Could not build the $NOUN section.</p>" > "$OUT"; FAIL=$((FAIL+1)); }
fi
}
signin_section exec "executive team" "$EXEC_RE" "$T/exec.html" "the failed-logins collector has not reported (or Entra ID is not connected). Check the Failed logins dashboard."
# ---------- 2b. Global administrators (added 16 Dec 2026) - who holds Global Administrator is looked up by the collector each run
signin_section admin "Global Administrator" "" "$T/admins.html" "the failed-logins collector could not list the Global Administrators (needs RoleManagement.Read.Directory) or has not reported."

# ---------- 7. Feeds: collectors with an up flag, plus the push-based security feeds; only problems are listed
: > "$T/feeds.rows"; FDOWN=0; FOK=0
for f in "Microsoft Defender / Entra|ms_security_up|ms_security_collector_last_run_timestamp" "Trend Vision One|tv1_up|tv1_collector_last_run_timestamp" \
         "FortiClient EMS|ems_up|ems_collector_last_run_timestamp" "FortiAnalyzer|faz_up|faz_collector_last_run_timestamp" "Nessus|nessus_up|nessus_collector_last_run_timestamp" \
         "Failed logins|max(login_section_ok{job=\"logins\"})|login_collector_last_run_timestamp"; do
  IFS='|' read -r nm up last <<<"$f"
  [[ $up == *"("* ]] || up="max($up)"
  u=$(qv "$up"); l=$(qv "time() - max($last)")
  if [ "$u" = "1" ]; then FOK=$((FOK+1)); continue; fi
  FDOWN=$((FDOWN+1)); [ -z "$u" ] && st="No data" || st="DOWN - numbers above are stale"
  echo "$nm|$st|$( [ -n "$l" ] && echo "$(human_age "$l") ago" || echo "-")" >> "$T/feeds.rows"
done
SECJOBS=${SECURITY_FEEDS:-kev|heimdal|secextra|entra_credentials|esg|powerdmarc|nist|mssecurity}
r=$(q "max by (job) (time() - push_time_seconds{job=~\"$SECJOBS\"})")
if [ -n "$r" ]; then
  while IFS=$'\t' read -r job secs; do
    lim=10800; [[ "$job" =~ ^($SLOW)$ ]] && lim=172800
    if [ "${secs%.*}" -gt "$lim" ]; then FDOWN=$((FDOWN+1)); echo "$job|Late - no data|$(human_age "$secs") ago" >> "$T/feeds.rows"; else FOK=$((FOK+1)); fi
  done < <(jq -r '.[] | "\(.metric.job)\t\(.value[1])"' <<<"$r")
fi
if [ -s "$T/feeds.rows" ]; then
  { echo '<table cellspacing="0" style="border-collapse:collapse;font-size:12px"><tr style="background:#f2f2f2;text-align:left"><th style="padding:4px 8px">Feed</th><th style="padding:4px 8px">Status</th><th style="padding:4px 8px">Last data</th></tr>'
    while IFS='|' read -r nm st la; do
      printf '<tr><td style="padding:4px 8px;border-bottom:1px solid #eee">%s</td><td style="padding:4px 8px;border-bottom:1px solid #eee;color:#c0392b;font-weight:bold">%s</td><td style="padding:4px 8px;border-bottom:1px solid #eee;color:#555">%s</td></tr>\n' "$(esc "$nm")" "$st" "$la"
    done < "$T/feeds.rows"
    echo "</table><p style=\"font-size:11px;color:#777\">$FOK other security feeds are reporting on time.</p>"; } > "$T/feeds.html"
else echo "<p style=\"color:#27ae60\">All $FOK security feeds are reporting on time.</p>" > "$T/feeds.html"; fi

# ---------- Today's top 3: critical alerts, red numbers, new alerts, feeds down - in that order
{
  jq -r "$WHERE"'.[] | select(.sev == "critical") | "<b style=\"color:#c0392b\">Critical:</b> \(.name)\(.wheres | few)"' "$T/groups.json"
  [ -f "$T/needs.html.red" ] && sed 's/^/<b style="color:#c0392b">Red number:<\/b> /' "$T/needs.html.red"
  jq -r "$WHERE"'.[] | select(.sev != "critical" and .new) | "<b style=\"color:#e67e22\">New:</b> \(.name)\(.wheres | few)"' "$T/groups.json"
  [ -s "$T/feeds.rows" ] && cut -d'|' -f1,3 "$T/feeds.rows" | sed 's/|/ - no data for /; s/^/<b style="color:#c0392b">Feed down:<\/b> /'
} 2>/dev/null | sed 's/&/\&amp;/g; s/&amp;\(amp;\|lt;\|gt;\|middot;\)/\&\1/g' | head -3 > "$T/top3.txt"
if [ -s "$T/top3.txt" ]; then
  { echo '<ol style="margin:4px 0 0 18px;padding:0;font-size:13px">'; sed 's/^/<li style="margin:2px 0">/; s/$/<\/li>/' "$T/top3.txt"; echo '</ol>'; } > "$T/top3.html"
else echo '<p style="color:#27ae60;margin:4px 0">Nothing needs action this morning.</p>' > "$T/top3.html"; fi

# ---------- assemble
if [ "$NRED" -gt 0 ] || [ "$NAC" != "0" ]; then STATUS="ACTION NEEDED"; SC="#c0392b"
elif [ "$NAMB" -gt 0 ] || [ "$FDOWN" -gt 0 ] || [ "$NA" != "0" ]; then STATUS="CHECK"; SC="#e67e22"
else STATUS="ALL CLEAR"; SC="#27ae60"; fi
SUBJ="[SOC] Morning security check - $STATUS - $NRED need action, $NA alerts ($NAC critical, $NAN new) - $DAY"
H='<div style="margin:18px 0 4px;font-size:15px;font-weight:bold;border-bottom:2px solid #1f3864;padding-bottom:2px">'
{
  echo '<div style="font-family:Arial,Helvetica,sans-serif;font-size:13px;color:#222;max-width:950px">'
  echo "<div style=\"border-left:6px solid $SC;padding:6px 12px\"><div style=\"font-size:18px;font-weight:bold\">SOC morning security check - <span style=\"color:$SC\">$STATUS</span></div>"
  echo "<div style=\"color:#555\">$DAY &middot; <b>$NRED</b> red and <b>$NAMB</b> amber numbers &middot; <b>$NA</b> security alerts firing (<b>$NAC</b> critical, <b>$NAN</b> new in 24h) &middot; <b>$NOV</b> cleared overnight &middot; <b>$FDOWN</b> feeds down</div></div>"
  echo "<p style=\"font-size:12px;color:#555;margin:8px 0\">Work top to bottom: red numbers and critical alerts first, then the queues. Log the check in Freshservice (who checked, what was actioned). Click any number to open its dashboard.</p>"
  echo "${H}Today's top 3</div>"; cat "$T/top3.html"
  echo "${H}1. Needs a person today</div>"; cat "$T/needs.html"
  echo "${H}2. Executive team - failed sign-ins (24h)</div>"; cat "$T/exec.html"
  echo "${H}2b. Global administrators - failed sign-ins (24h)</div>"; cat "$T/admins.html"
  echo "${H}3. Security alerts firing</div>"; cat "$T/alerts.html"
  echo "${H}4. Fired overnight and cleared</div>"; cat "$T/overnight.html"
  echo "${H}5. Work queues</div>"; cat "$T/queues.html"
  if [ "$POSTURE_DAY" = 1 ]; then echo "${H}6. Security posture (week on week)</div>"; cat "$T/posture.html"
  else echo "${H}6. Security posture</div><p style=\"font-size:12px;color:#777;margin:4px 0\">Week-on-week posture is in Monday's digest. Live view: <a href=\"$G/d/cabi-hub-soc?dtab=overview\">SOC overview</a>.</p>"; fi
  echo "${H}7. Security feeds</div>"; cat "$T/feeds.html"
  echo "<p style=\"margin-top:16px\"><a href=\"$G/d/cabi-hub-soc?dtab=overview\" style=\"background:#1f6feb;color:#fff;padding:6px 12px;border-radius:4px;text-decoration:none\">Open the SOC dashboard</a> &nbsp; <a href=\"$G/d/cabi-hub-soc?dtab=cyber-essentials\">Cyber Essentials</a> &middot; <a href=\"$G/d/cabi-hub-soc?dtab=identity\">Failed logins</a> &middot; <a href=\"$G/d/cabi-hub-noc?dtab=alerts\">All alerts</a></p>"
  echo "<p style=\"color:#888;font-size:11px;border-top:1px solid #ddd;padding-top:6px\">Sent every weekday at 07:55 by CronJob monitoring/soc-digest. Silenced (acknowledged) alerts are not listed. Critical security alerts are also emailed straight away. What each alert means: <a href=\"$RUNBOOK\">CABI alert runbook</a>.</p></div>"
} > "$T/body.html"

# Arial everywhere: Outlook does not pass the outer font down into tables, so put it on every element
sed -i 's/font-family:Segoe UI,Arial,sans-serif;//g; s/style="/style="font-family:Arial,Helvetica,sans-serif;/g' "$T/body.html"
if [ "$MODE" = "--dry-run" ]; then
  cp "$T/body.html" /tmp/soc-digest.html
  echo "== To: $TO"; echo "== Subject: $SUBJ"
  sed 's/<\/tr>/\n/g; s/<\/div>/\n/g; s/<[^>]*>/ /g; s/&middot;/-/g; s/&#9650;/+/g; s/&#9660;/-/g; s/&amp;/\&/g; s/  */ /g' "$T/body.html" | grep -v '^ *$' | head -200
  echo "== HTML written to /tmp/soc-digest.html ($FAIL queries returned no data)"; exit 0
fi
{ printf 'From: CABI SOC <%s>\nTo: %s\nSubject: %s\nMIME-Version: 1.0\nContent-Type: text/html; charset=UTF-8\nContent-Transfer-Encoding: base64\n\n' "$FROM" "$TO" "$SUBJ"; base64 -w 76 "$T/body.html"; } > "$T/mail.eml"
RCPT=(); IFS=',' read -r -a R <<<"$TO"; for x in "${R[@]}"; do RCPT+=(--mail-rcpt "$x"); done
if curl -s --crlf --noproxy "*" --max-time 60 --url "$SMTP" --mail-from "$FROM" "${RCPT[@]}" -T "$T/mail.eml"; then
  echo "SOC digest sent: $STATUS ($NRED red, $NA alerts, $FAIL queries with no data)"
else echo "$(date -u +%FT%T) ERROR: sending SOC digest failed" >&2; exit 1; fi


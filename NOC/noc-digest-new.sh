#!/usr/bin/env bash
# NOC morning digest: one email to IT Operations each weekday with
#   Today's top 3          - criticals, red key numbers, then new warnings / red certificates / stale feeds
#   1. Status by area      - every NOC area, alerts firing, worst severity (same areas as the NOC wall screen)
#   2. Alerts firing now   - grouped by alert; "New or changed" = not firing this time yesterday, then "Ongoing"
#   3. Overnight           - alerts that fired in the last 24h and have since cleared, with where (Prometheus history)
#   4. Certificates and domains due in 30 days
#   5. Key numbers         - websites, devices, Kubernetes, Windows, network, storage, Hyper-V, helpdesk, feeds
#   6. Server and laptop estate - Mondays only (week on week)
#   7. Monitoring feeds    - only feeds that are late, plus a count of the rest
# 2026-12-16: grouped alerts, new-vs-ongoing, duplicates hidden, daily feeds judged as daily, devices split from websites.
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
    [ "$c" = red ] && { nr=$((nr+1)); echo "$name: $v$unit" >> "$out.red"; }; [ "$c" = amber ] && na=$((na+1)); [ -z "$v" ] && FAIL=$((FAIL+1))
    [ $i -gt 0 ] && [ $((i%5)) -eq 0 ] && echo '</tr><tr>' >> "$out"
    tile "$name" "$v" "$c" "$dash" "$unit" "$(delta "$v" "$p" "$d" "$lbl")" >> "$out"; i=$((i+1))
  done <<<"$spec"
  while [ $((i%5)) -ne 0 ]; do echo '<td></td>' >> "$out"; i=$((i+1)); done
  echo '</tr></table>' >> "$out"; echo "$nr $na"; }

# feeds that only report once a day (judged stale after 2 days, not 1 hour)
SLOW=${SLOW_FEEDS:-nessus|laptops|servers|eol|workplan|kev|k8scve|aks-changes|azure-cost|azure-la|certs_domains|upgrade-readiness}
# where an alert is: the first label that names a thing (same order everywhere in this digest)
WHERE='def where: (.hostname // .host // .server // .vm // .ap // .edge // .circuit // .policy // .dc // .switch // .device // .site // .repo // .job_name // .node // .persistentvolumeclaim // .pod //
        ((.instance // "") | sub("^https?://"; "") | sub(":[0-9]+$"; "") | select(. != "")) // .namespace // .name // "-");
  def esc: tostring | gsub("&";"&amp;") | gsub("<";"&lt;") | gsub(">";"&gt;");
  def age: if . < 3600 then "\((./60)|floor)m" elif . < 172800 then "\((./3600)|floor)h" else "\((./86400)|floor) days" end;
  def places: unique | if length > 8 then (.[:8] | join(", ")) + " +\(length - 8) more" else join(", ") end;
  def areaname: if . == "Storage & VMware" then "Storage & virtualisation" else . end;'

# ---------- 1. Status by area (colour = worst severity firing, value = alerts firing)
AREAS='Kubernetes;cabi-hub-k8s?dtab=overview
AKS;cabi-hub-k8s?dtab=aks
Websites;cabi-hub-dev?dtab=websites
Windows;cabi-hub-noc?dtab=servers
Storage & VMware;cabi-hub-noc?dtab=virtualisation
Network;cabi-hub-noc?dtab=network
Backups;cabi-hub-noc?dtab=backups
Helpdesk;cabi-hub-service?dtab=helpdesk
Monitoring feeds;cabi-hub-noc?dtab=alerts
Other;cabi-hub-noc?dtab=alerts'
echo "<table cellspacing=\"4\" style=\"$FONT;border-collapse:separate;width:100%;table-layout:fixed;font-size:12px\"><tr>" > "$T/areas.html"; i=0; AR=0; AA=0
while IFS=';' read -r area dash; do
  [ -n "$area" ] || continue
  n=$(qv "count(cabi:noc_alerts{area=\"$area\",severity=~\"critical|warning\"}) or vector(0)"); s=$(qv "max(cabi:noc_alerts:severity{area=\"$area\"}) or vector(0)")
  p=$(qv "count(cabi:noc_alerts{area=\"$area\",severity=~\"critical|warning\"}) or vector(0)" $((NOW-86400)))
  case "$s" in 2) c=red; AR=$((AR+1));; 1) c=amber; AA=$((AA+1));; 0) c=green;; *) c=grey; FAIL=$((FAIL+1));; esac
  [ $i -gt 0 ] && [ $((i%5)) -eq 0 ] && echo '</tr><tr>' >> "$T/areas.html"
  case "$area" in "Storage & VMware") shown="Storage & virtualisation";; *) shown=$area;; esac   # label kept for alert_areas.py
  lbl=$([ "$c" = green ] && echo "OK" || echo "firing"); tile "$shown" "$n" "$c" "$dash" "" "$(delta "$n" "$p" down "since yesterday")" >> "$T/areas.html"; i=$((i+1))
done <<<"$AREAS"
echo '</tr></table>' >> "$T/areas.html"

# ---------- 2. Alerts firing now (everything except security), grouped by alert
#   New or changed = this alert was not firing on that thing this time yesterday (Prometheus ALERTS history);
#   if that history cannot be read, falls back to "started in the last 24 hours".
#   Hidden because a more specific alert says the same thing: TargetDown for linux/windows when the exporter-down alert
#   for that job is firing; WindowsServerUpdatesOverdue when ServersCriticalUpdatesOver14Days (Heimdal, names the servers) is.
YA=$(q 'ALERTS{alertstate="firing",alertname!~"Watchdog|InfoInhibitor"}' $((NOW-86400)))
if curl -sf --noproxy "*" --max-time 30 "$AM/api/v2/alerts?active=true&silenced=false&inhibited=false" -o "$T/alerts.json"; then
  jq --arg r "$SECURITY_RECEIVERS" --argjson now "$NOW" --argjson y "${YA:-null}" "$WHERE"'
    ($r | split(",")) as $rs
    | (if $y == null then null else ([$y[] | .metric | "\(.alertname)|\(where)"] | map({key: ., value: true}) | from_entries) end) as $yk
    | [ .[] | select((any(.receivers[]?.name; IN($rs[])) or .labels.team == "security") | not)
        | select(.labels.severity == "warning" or .labels.severity == "critical")
        | select(.labels.alertname != "Watchdog" and .labels.alertname != "InfoInhibitor")
        | . as $a | ($a.labels) as $l
        | { name: $l.alertname, sev: $l.severity, job: ($l.job // ""), where: ($l | where),
            what: ($a.annotations.summary // $a.annotations.message // ""), desc: ($a.annotations.description // ""),
            age: ($now - ($a.startsAt | sub("\\.[0-9]+"; "") | fromdateiso8601)) } ]
    | (map(.name) | unique) as $names
    | map(select(
        (.name == "TargetDown" and ((.job == "linux" and ($names | index("LinuxExporterDown"))) or (.job == "windows" and ($names | index("WindowsExporterDown"))))) or
        (.name == "WindowsServerUpdatesOverdue" and ($names | index("ServersCriticalUpdatesOver14Days")))
        | not))
    | map(. + {new: (if $yk == null then .age < 86400 else ($yk["\(.name)|\(.where)"] | not) end)})
    | sort_by(.sev != "critical", .name, -.age)' "$T/alerts.json" > "$T/list.json"
  # one row per alert name (per new/ongoing): worst severity, every place, each different summary once, the description once
  jq '[group_by([(.new | not), .name])[] | {name: .[0].name, new: .[0].new, n: length,
        sev: (if any(.sev == "critical") then "critical" else "warning" end),
        wheres: [.[].where], whats: ([.[].what] | unique), desc: .[0].desc, age: (map(.age) | max)}]
      | sort_by(.sev != "critical", .name)' "$T/list.json" > "$T/groups.json"
  jq -r --arg t "$TABLE" --arg hist "$([ -n "$YA" ] && echo yes || echo no)" "$WHERE"'
    def td: "padding:4px 6px;border-bottom:1px solid #eee";
    def badge: "<span style=\"color:#fff;background:\(if .sev=="critical" then "#c0392b" else "#e67e22" end);padding:1px 5px;border-radius:3px;font-size:10px\">\(.sev|ascii_upcase)</span>";
    def summaries($max): (if (.whats|length) > $max then .whats[:$max] + ["+\((.whats|length) - $max) more"] else .whats end) | map(esc) | join("<br>");
    (map(select(.new))) as $new | (map(select(.new | not))) as $old
    | if length == 0 then "<p style=\"color:#27ae60\">Nothing firing.</p>" else
      "<div style=\"font-weight:bold;margin:6px 0 2px\">New or changed since yesterday (\($new | map(.n) | add // 0))</div>",
      (if ($new|length) == 0 then "<p style=\"color:#27ae60;margin:2px 0\">Nothing new - everything below was already firing yesterday.</p>" else
       "<table cellspacing=\"0\" style=\"\($t);table-layout:fixed\"><col style=\"width:80px\"><col style=\"width:190px\"><col style=\"width:170px\"><col><col style=\"width:55px\">",
       ($new[] | "<tr style=\"vertical-align:top\"><td style=\"\(td)\">\(badge)</td><td style=\"\(td)\">\(.name|esc)\(if .n > 1 then " <span style=\"color:#777\">x\(.n)</span>" else "" end)</td><td style=\"\(td)\"><b>\(.wheres|places|esc)</b></td><td style=\"\(td)\">\(summaries(6))\(if .desc != "" then "<br><span style=\"color:#777\">\(.desc|esc)</span>" else "" end)</td><td style=\"\(td);color:#555\">\(.age|age)</td></tr>"),
       "</table>" end),
      "<div style=\"font-weight:bold;margin:10px 0 2px\">Ongoing - already firing yesterday (\($old | map(.n) | add // 0))</div>",
      (if ($old|length) == 0 then "<p style=\"color:#27ae60;margin:2px 0\">Nothing ongoing.</p>" else
       "<table cellspacing=\"0\" style=\"\($t);table-layout:fixed;color:#444\"><col style=\"width:80px\"><col style=\"width:190px\"><col style=\"width:170px\"><col><col style=\"width:55px\">",
       ($old[] | "<tr style=\"vertical-align:top\"><td style=\"\(td)\">\(badge)</td><td style=\"\(td)\">\(.name|esc)\(if .n > 1 then " <span style=\"color:#777\">x\(.n)</span>" else "" end)</td><td style=\"\(td)\">\(.wheres|places|esc)</td><td style=\"\(td);color:#777\">\(summaries(2))</td><td style=\"\(td);color:#555\">\(.age|age)</td></tr>"),
       "</table>" end),
      (if $hist == "no" then "<p style=\"font-size:11px;color:#777\">Could not read yesterday'"'"'s alerts, so New = started in the last 24 hours.</p>" else "" end)
    end' "$T/groups.json" > "$T/alerts.html"
  NA=$(jq length "$T/list.json"); NAC=$(jq '[.[]|select(.sev=="critical")]|length' "$T/list.json"); NAN=$(jq '[.[]|select(.new)]|length' "$T/list.json")
else
  echo '<p style="color:#c0392b"><b>Could not read Alertmanager</b> - check the NOC dashboard directly.</p>' > "$T/alerts.html"; NA="?"; NAC="?"; NAN="?"; FAIL=$((FAIL+1)); echo '[]' > "$T/groups.json"
fi

# ---------- 3. Overnight: fired in the last 24h, cleared now (one row per alert, with every place it fired)
NS='area!="Security"'
r1=$(q "max_over_time(cabi:noc_alerts:severity{$NS}[24h]) unless on (alertname) cabi:noc_alerts")
r2=$(q "count_over_time((max by (alertname) (cabi:noc_alerts{$NS}))[24h:5m]) * 5 / 60")
if [ -n "$r1" ] && [ "$(jq length <<<"$r1")" -gt 0 ]; then
  jq -rn --argjson a "$r1" --argjson h "${r2:-[]}" --arg t "$TABLE" "$WHERE"'
    def td: "padding:4px 6px;border-bottom:1px solid #eee";
    ($h | map({key: .metric.alertname, value: (.value[1]|tonumber)}) | from_entries) as $hrs
    | ($a | group_by(.metric.alertname) | map({area: (.[0].metric.area // "Other"), name: .[0].metric.alertname, sev: (map(.value[1]|tonumber) | max),
          wheres: [.[].metric | where | select(. != "-")], hrs: ($hrs[.[0].metric.alertname] // 0)}) | sort_by(-.sev, -.hrs)) as $rows
    | "<table cellspacing=\"0\" style=\"\($t)\"><tr style=\"background:#f2f2f2;text-align:left\"><th style=\"padding:4px 6px\">Worst</th><th style=\"padding:4px 6px\">Area</th><th style=\"padding:4px 6px\">Alert</th><th style=\"padding:4px 6px\">Where</th><th style=\"padding:4px 6px\">Hours firing (24h)</th></tr>",
      ($rows[] | "<tr style=\"vertical-align:top\"><td style=\"\(td)\"><span style=\"color:\(if .sev==2 then "#c0392b" elif .sev==1 then "#e67e22" else "#555" end);font-weight:bold\">\(if .sev==2 then "CRITICAL" elif .sev==1 then "WARNING" else "info" end)</span></td><td style=\"\(td)\">\(.area|areaname|esc)</td><td style=\"\(td)\">\(.name|esc)</td><td style=\"\(td)\"><b>\(if (.wheres|length) == 0 then "-" else (.wheres|places|esc) end)</b></td><td style=\"\(td);color:#555\">\(.hrs*10|round/10)</td></tr>"),
      "</table><p style=\"font-size:11px;color:#777\">These have cleared, but check anything critical or long-running happened as expected (planned work, backups, reboots).</p>"' > "$T/overnight.html"
  NOV=$(jq '[.[].metric.alertname] | unique | length' <<<"$r1")
else echo '<p style="color:#27ae60">Nothing fired and cleared overnight.</p>' > "$T/overnight.html"; NOV=0; fi

# ---------- Certificates and domains due in the next 30 days (cabi-certs-digest)
CX='((max by (host) (cert_expiry_timestamp) - time()) / 86400)'
TI='max by (host, role, products, owner, ssl_supplier) (cert_target_info{role=~"Website|Redirect"})'
rc=$(q "(($CX <= 30) and ($CX > -30)) * on (host) group_left (role, products, owner, ssl_supplier) $TI")
rt=$(q "max by (host, status, error) (cert_status_info{role=\"Website\",status=~\"Name mismatch|Untrusted\"}) * on (host) group_left (role, products, owner, ssl_supplier) $TI")
rd=$(q "((max by (domain, registrar) (cert_domain_expiry_timestamp) - time()) / 86400 <= 30) and on (domain) max by (domain) (cert_domain_info{domain_status!~\"(?i)expiring|expired|transferred\"})")
OLD=$(qv "count(($CX <= -30) and on (host) cert_target_info{role=\"Website\"}) or vector(0)")
CRED=0; CAMB=0; NCERT=0
if [ -z "$(qv 'count(cert_target_info)')" ]; then
  echo '<p style="color:#c0392b"><b>No certificate data</b> - the cert collector is not reporting (kubectl -n monitoring get jobs | grep cert).</p>' > "$T/certs.html"; FAIL=$((FAIL+1))
else
  jq -n --argjson c "${rc:-[]}" --argjson t "${rt:-[]}" --argjson d "${rd:-[]}" '
    [ ($c[] | {kind: "Certificate", name: .metric.host, days: (.value[1]|tonumber|if . < 0 then -((-.)|ceil) else floor end), state: "", what: (.metric.products // ""),
               owner: (.metric.owner // ""), via: (.metric.ssl_supplier // ""), role: (.metric.role // "")}),
      ($t[] | {kind: "Certificate", name: .metric.host, days: null, state: .metric.status, what: ((.metric.products // "") + (if (.metric.error // "") != "" then " - " + .metric.error else "" end)),
               owner: (.metric.owner // ""), via: (.metric.ssl_supplier // ""), role: "Website"}),
      ($d[] | {kind: "Domain", name: .metric.domain, days: (.value[1]|tonumber|floor), state: "", what: "Domain registration", owner: "", via: (.metric.registrar // ""), role: ""}) ]
    | map(. + {red: (.days == null or .days <= 7)}) | sort_by(.days // -9999)' > "$T/certs.json"
  NCERT=$(jq length "$T/certs.json"); CRED=$(jq '[.[]|select(.red)]|length' "$T/certs.json"); CAMB=$((NCERT - CRED))
  jq -r --arg t "$TABLE" --arg g "$G" --argjson old "${OLD:-0}" '
    def esc: tostring | gsub("&";"&amp;") | gsub("<";"&lt;") | gsub(">";"&gt;");
    def cell: "padding:4px 6px;border-bottom:1px solid #eee";
    (if length == 0 then "<p style=\"color:#27ae60\">Nothing due - every certificate and domain we keep is good for 30 days or more.</p>" else
    "<table cellspacing=\"0\" style=\"\($t)\"><tr style=\"background:#f2f2f2;text-align:left\"><th style=\"padding:4px 6px\">When</th><th style=\"padding:4px 6px\">Site / domain</th><th style=\"padding:4px 6px\">Product</th><th style=\"padding:4px 6px\">Owner</th><th style=\"padding:4px 6px\">Renew via</th></tr>",
    (.[] | (if .red then "#c0392b" else "#e67e22" end) as $c
      | (if .days == null then .state elif .days < 0 then "EXPIRED \(-.days - 1 | if . == 0 then "today" else "\(.)d ago" end)" elif .days == 0 then "expires today" else "\(.days) days" end) as $w
      | "<tr style=\"vertical-align:top\"><td style=\"\(cell)\"><span style=\"color:#fff;background:\($c);padding:1px 5px;border-radius:3px;font-size:10px;white-space:nowrap\">\($w|esc)</span></td><td style=\"\(cell)\"><b>\(if .kind == "Certificate" then "<a href=\"https://\(.name|esc)\" style=\"color:#1f3864\">\(.name|esc)</a>" else (.name|esc) + " <span style=\"color:#777\">(domain)</span>" end)</b>\(if .role == "Redirect" then " <span style=\"color:#777\">(redirect)</span>" else "" end)</td><td style=\"\(cell)\">\(.what|esc)</td><td style=\"\(cell)\">\(.owner|esc)</td><td style=\"\(cell)\">\(.via|esc)</td></tr>"),
    "</table>" end),
    "<p style=\"font-size:11px;color:#777\">Red = expired, under 7 days, or a browser rejects it. Renew, or if the site is retired update the Master Products workbook so it stops being checked.\(if $old > 0 then " <b>\($old)</b> more websites have been expired for over 30 days - see the " else " Full list: " end)<a href=\"\($g)/d/cabi-hub-noc?dtab=certificates\">Certificates tab</a>.</p>"' "$T/certs.json" > "$T/certs.html"
fi

# ---------- 4. Key numbers (since yesterday)   name;expr;amber;red;direction;dashboard;unit
KEY='Websites down;count(probe_success{job=~".*blackbox.*"} == 0) or vector(0);1;1;down;cabi-hub-dev?dtab=websites;
Critical devices down;count(probe_success{job=~"infra-.*",criticality="critical"} == 0) or vector(0);1;1;down;cabi-hub-noc?dtab=overview;
Other devices down;count(probe_success{job=~"infra-.*",criticality="standard"} == 0) or vector(0);1;5;down;cabi-hub-noc?dtab=overview;
Kubernetes nodes not ready;count(kube_node_status_condition{condition="Ready",status="true"} == 0) or vector(0);1;1;down;cabi-hub-k8s?dtab=overview;
Pods not running;count(max by (namespace, pod) (kube_pod_status_phase{phase=~"Pending|Failed|Unknown"}) == 1) or vector(0);1;10;down;cabi-hub-k8s?dtab=overview;
Windows servers not reporting;count(up{job="windows"} == 0) or vector(0);1;5;down;cabi-hub-noc?dtab=servers;
FortiSwitches offline;count(fortigate_switch_up{job="fortigate"} == 0) or vector(0);1;1;down;cabi-hub-noc?dtab=network;
Site VPNs down;count(fortigate_ipsec_tunnel_up{job="fortigate"} == 0) or vector(0);1;1;down;cabi-hub-noc?dtab=network;
FortiAPs not connected;count(fortigate_ap_up{job="fortigate",ap=~"AP-.*"} == 0) or vector(0);1;3;down;cabi-hub-noc?dtab=network;
iOmart VMs powered off;count(vcd_vm_powered_on{job="vcd"} == 0) or vector(0);1;3;down;cabi-hub-noc?dtab=virtualisation;
iOmart storage used;max(100 * vcd_storage_policy_used_mb{job="vcd"} / (vcd_storage_policy_limit_mb{job="vcd"} > 0));75;85;down;cabi-hub-noc?dtab=virtualisation;%
iOmart failed tasks (24h);max(vcd_tasks_failed_24h{job="vcd"}) or vector(0);1;5;down;cabi-hub-noc?dtab=virtualisation;
ME5 SAN pool used;max(cabi:me5_pool_used:percent);85;95;down;cabi-hub-noc?dtab=virtualisation;%
Oldest AWS backup (hours);max((time() - max by (region, volume_id) (aws_ebs_snapshot_latest_timestamp{job="aws"})) / 3600 and on (region, volume_id) max by (region, volume_id) (aws_ebs_volume_info{job="aws",backup_tag!=""}));26;50;down;cabi-hub-noc?dtab=backups;h
Hyper-V cluster nodes down;count(max by (node) (cabi_hyperv_cluster_node_up) == 0) or vector(0);1;1;down;cabi-hub-noc?dtab=hyper-v;
Hyper-V CSV free (lowest);min(cabi_hyperv_csv_free_bytes / cabi_hyperv_csv_size_bytes) * 100;15;7;up;cabi-hub-noc?dtab=hyper-v;%
Hyper-V replicas not healthy;count(max by (vm) (cabi_hyperv_replication_ok{mode="Primary"}) == 0) or vector(0);1;1;down;cabi-hub-noc?dtab=hyper-v;
Hyper-V longest replica lag;max(time() - max by (vm) (cabi_hyperv_replication_last_timestamp)) / 60;30;60;down;cabi-hub-noc?dtab=hyper-v;m
Hyper-V checkpoint / VM issues;(count((time() - cabi_hyperv_vm_checkpoint_oldest_timestamp) > 7*86400) or vector(0)) + (sum(cabi_hyperv_vm_orphan_avhdx) or vector(0)) + (count(cabi_hyperv_vm_heartbeat == 0) or vector(0));1;3;down;cabi-hub-noc?dtab=hyper-v;
Open helpdesk tickets;count(freshservice_open_ticket) or vector(0);100000;100000;down;cabi-hub-service?dtab=helpdesk;'
FEEDQ="count(((time() - max by (job) (push_time_seconds{job!~\"$SLOW\",job!=\"\"})) > 10800) or ((time() - max by (job) (push_time_seconds{job=~\"$SLOW\"})) > 172800)) or vector(0)"
KEY="$KEY
Feeds stale;$FEEDQ;1;3;down;cabi-hub-noc?dtab=overview;"
read -r KRED KAMB <<<"$(tiles "$KEY" 86400 "since yesterday" "$T/key.html")"
# what is down right now (websites and monitored devices; iDRACs and other 'info' devices left out)
rdn=$(q 'probe_success{criticality!="info"} == 0')
if [ -n "$rdn" ] && [ "$(jq length <<<"$rdn")" -gt 0 ]; then
  jq -r "$WHERE"'"<p style=\"font-size:12px;margin:4px 0\"><b>Down now:</b> " + ([.[] | .metric | "<b>\((.device // (.instance | sub("^https?://"; "") | sub("/$"; "")))|esc)</b> <span style=\"color:#777\">(\([.site, .type, .check] | map(select(. != null and . != "")) | join(", ") | esc))</span>"] | join(" &middot; ")) + "</p>"' <<<"$rdn" >> "$T/key.html"
fi
# ---------- AWS Juno GPU server: on/off in the last 24h (AWS collector every 15 minutes, so times are to ~15 minutes)
JM=${JUNO_MATCH:-(?i).*juno.*}
r=$(curl -sf --noproxy "*" --max-time 25 -G "$PROM/api/v1/query_range" --data-urlencode "query=max by (name) (aws_ec2_instance_running{job=\"aws\",name=~\"$JM\"})" \
     --data-urlencode "start=$((NOW-86400))" --data-urlencode "end=$NOW" --data-urlencode "step=300" | jq -c '.data.result // []' 2>/dev/null)
if [ -n "$r" ] && [ "$(jq length <<<"$r")" -gt 0 ]; then
  jq -r --arg t "$TABLE" '
    def esc: tostring | gsub("&";"&amp;") | gsub("<";"&lt;") | gsub(">";"&gt;");
    def when: strflocaltime("%a %d %b %H:%M");
    def td: "padding:4px 6px;border-bottom:1px solid #eee";
    "<table cellspacing=\"0\" style=\"\($t)\"><tr style=\"background:#f2f2f2;text-align:left\"><th style=\"padding:4px 6px\">Server</th><th style=\"padding:4px 6px\">Now</th><th style=\"padding:4px 6px\">Since</th><th style=\"padding:4px 6px\">Hours on (24h)</th><th style=\"padding:4px 6px\">Turned on / off in the last 24 hours</th></tr>",
    (.[] | .metric.name as $n | [.values[] | {t: .[0], v: (.[1]|tonumber)}] as $s
      | [range(1; $s|length) as $i | select($s[$i].v != $s[$i-1].v) | $s[$i]] as $ev
      | ($s[-1].v) as $now
      | (if ($ev|length) > 0 then ($ev[-1].t | when) else "all of the last 24 hours" end) as $since
      | ([$s[] | select(.v == 1)] | length * 300 / 3600 * 10 | round / 10) as $hrs
      | "<tr><td style=\"\(td)\"><b>\($n|esc)</b></td><td style=\"\(td)\"><span style=\"color:#fff;background:\(if $now==1 then "#1f6feb" else "#7f8c8d" end);padding:1px 6px;border-radius:3px;font-size:11px\">\(if $now==1 then "ON" else "OFF" end)</span></td><td style=\"\(td)\">\($since)</td><td style=\"\(td)\">\($hrs)</td><td style=\"\(td)\">\(if ($ev|length)==0 then "<span style=\"color:#999\">no change</span>" else ([$ev[] | "\(if .v==1 then "<b>on</b>" else "off" end) \(.t|when)"] | join(" &middot; ")) end)</td></tr>"),
    "</table><p style=\"font-size:11px;color:#777\">From the AWS collector (every 15 minutes), so times are accurate to about 15 minutes. The GPU server costs money while it is on.</p>"' <<<"$r" > "$T/juno.html"
else echo '<p style="color:#999">No AWS instance with "juno" in its name found, or the AWS feed has no data.</p>' > "$T/juno.html"; fi
# ---------- 5. Estate (week on week)
ESTATE='Servers not monitored;max(server_required_agent{agent="Monitoring",state="missing"}) or vector(0);1;5;down;cabi-hub-service?dtab=estate;
Server monitoring down;max(server_required_agent{agent="Monitoring",state="silent"}) or vector(0);1;5;down;cabi-hub-service?dtab=estate;
Server updates missing;max(server_missing_updates_total) or vector(0);1;20;down;cabi-hub-service?dtab=estate;
Server P1 actions;max(server_by_priority{priority="P1"}) or vector(0);1;10;down;cabi-hub-service?dtab=estate;
Servers powered off;max(server_devices{status="Powered off"}) or vector(0);1;10;down;cabi-hub-service?dtab=estate;
Laptop P1 actions;max(laptop_helpdesk_laptops_by_priority{priority="P1"}) or vector(0);1;10;down;cabi-hub-service?dtab=estate;
Laptops not seen 90 days+;sum(laptop_devices{class="laptop",status="Dormant"}) or vector(0);1;25;down;cabi-hub-service?dtab=estate;
Laptops past replacement age;max(laptop_active_replace_overdue) or vector(0);1;50;down;cabi-hub-service?dtab=estate;
Auto-fix needs a person;sum(server_autofix_servers{result=~"failed|manual"}) or vector(0);1;5;down;cabi-hub-service?dtab=estate;
Auto-fix queued;sum(server_autofix_servers{result="queued"}) or vector(0);100000;100000;down;cabi-hub-service?dtab=estate;'
ESTATE_DAY=0
if [ "$(TZ=Europe/London date +%u)" = 1 ] || [ "${ESTATE_DAILY:-0}" = 1 ]; then
  ESTATE_DAY=1; read -r ERED EAMB <<<"$(tiles "$ESTATE" 604800 "in 7 days" "$T/estate.html")"
fi

# ---------- 7. Monitoring feeds: only the late ones (regular feeds: no data for 3 hours; daily feeds: 2 days)
r=$(q 'max by (job) (time() - push_time_seconds{job!=""})')
if [ -n "$r" ]; then
  jq --arg slow "^($SLOW)$" 'map({job: .metric.job, s: (.value[1]|tonumber)} | . + {daily: (.job | test($slow))}
      | . + {c: (if .daily then (if .s > 172800 then "red" else "ok" end) else (if .s > 10800 then "red" else "ok" end) end)})
      | sort_by(-.s)' <<<"$r" > "$T/feeds.json"
  jq -r --arg t "$TABLE" "$WHERE"'
    map(select(.c != "ok")) as $late | (length - ($late|length)) as $ok
    | if ($late|length) == 0 then "<p style=\"color:#27ae60\">All \(length) feeds are reporting on time.</p>" else
      "<table cellspacing=\"0\" style=\"\($t);width:auto\"><tr style=\"background:#f2f2f2;text-align:left\"><th style=\"padding:4px 8px\">Feed</th><th style=\"padding:4px 8px\">Last data</th><th style=\"padding:4px 8px\">Expected</th></tr>",
      ($late[] | "<tr><td style=\"padding:3px 8px;border-bottom:1px solid #eee\">\(.job|esc)</td><td style=\"padding:3px 8px;border-bottom:1px solid #eee;color:\(if .c == "red" then "#c0392b" else "#e67e22" end);font-weight:bold\">\(.s|age) ago</td><td style=\"padding:3px 8px;border-bottom:1px solid #eee;color:#777\">\(if .daily then "daily" else "at least every 3 hours" end)</td></tr>"),
      "</table><p style=\"font-size:11px;color:#777\">\($ok) other feeds are reporting on time. A late feed means that system'"'"'s numbers above are out of date.</p>" end' "$T/feeds.json" > "$T/feeds.html"
  FDOWN=$(jq '[.[] | select(.c == "red")] | length' "$T/feeds.json")
else echo '<p style="color:#c0392b">Could not read the feed list from Prometheus.</p>' > "$T/feeds.html"; FDOWN="?"; FAIL=$((FAIL+1)); echo '[]' > "$T/feeds.json"; fi

# ---------- Today's top 3: criticals, red key numbers, new warnings, red certificates, stale feeds - in that order
{
  jq -r '.[] | select(.sev == "critical") | "<b style=\"color:#c0392b\">Critical:</b> \(.name)\(.wheres | map(select(. != "-")) | unique | if length == 0 then "" elif length > 3 then " - " + (.[:3] | join(", ")) + " +\(length-3) more" else " - " + join(", ") end)"' "$T/groups.json"
  [ -f "$T/key.html.red" ] && sed 's/^/<b style="color:#c0392b">Red key number:<\/b> /' "$T/key.html.red"
  jq -r '.[] | select(.sev != "critical" and .new) | "<b style=\"color:#e67e22\">New:</b> \(.name)\(.wheres | map(select(. != "-")) | unique | if length == 0 then "" elif length > 3 then " - " + (.[:3] | join(", ")) + " +\(length-3) more" else " - " + join(", ") end)"' "$T/groups.json"
  [ -f "$T/certs.json" ] && jq -r '.[] | select(.red) | "<b style=\"color:#c0392b\">Certificate:</b> \(.name) - \(if .days == null then .state elif .days < 0 then "expired" else "\(.days) days left" end)"' "$T/certs.json"
  jq -r '.[] | select(.c == "red") | "<b style=\"color:#c0392b\">Feed stale:</b> \(.job) - no data for \(if .s < 172800 then "\(.s/3600|floor) hours" else "\(.s/86400|floor) days" end)"' "$T/feeds.json"
} 2>/dev/null | sed 's/&/\&amp;/g; s/&amp;\(amp;\|lt;\|gt;\|middot;\)/\&\1/g' | head -3 > "$T/top3.txt"
if [ -s "$T/top3.txt" ]; then
  { echo '<ol style="margin:4px 0 0 18px;padding:0;font-size:13px">'; sed 's/^/<li style="margin:2px 0">/; s/$/<\/li>/' "$T/top3.txt"; echo '</ol>'; } > "$T/top3.html"
else echo '<p style="color:#27ae60;margin:4px 0">Nothing needs action this morning.</p>' > "$T/top3.html"; fi

# ---------- assemble
if [ "$AR" -gt 0 ] || [ "$NAC" != "0" ] || [ "$KRED" -gt 0 ] || [ "$CRED" -gt 0 ]; then STATUS="ACTION NEEDED"; SC="#c0392b"
elif [ "$AA" -gt 0 ] || [ "$KAMB" -gt 0 ] || [ "$CAMB" -gt 0 ] || [ "$FDOWN" != "0" ] || [ "$NA" != "0" ]; then STATUS="CHECK"; SC="#e67e22"
else STATUS="ALL CLEAR"; SC="#27ae60"; fi
SUBJ="[NOC] Morning check - $STATUS - $NA alerts ($NAC critical, $NAN new), $NOV cleared overnight - $DAY"
H="<div style=\"$FONT;margin:18px 0 4px;font-size:15px;font-weight:bold;border-bottom:2px solid #1f3864;padding-bottom:2px\">"
{
  echo "<div style=\"$FONT;font-size:13px;color:#222;max-width:950px\">"
  echo "<div style=\"border-left:6px solid $SC;padding:6px 12px\"><div style=\"font-size:18px;font-weight:bold\">NOC morning check - <span style=\"color:$SC\">$STATUS</span></div>"
  echo "<div style=\"color:#555\">$DAY &middot; <b>$NA</b> alerts firing (<b>$NAC</b> critical, <b>$NAN</b> new in 24h) &middot; <b>$NOV</b> cleared overnight &middot; <b>$KRED</b> red key numbers &middot; <b>$FDOWN</b> feeds stale &middot; <b>$NCERT</b> certificates / domains due</div></div>"
  echo "<p style=\"font-size:12px;color:#555;margin:8px 0\">Work top to bottom: red areas and critical alerts first, then anything new, then the overnight list. Acknowledge what you pick up (silence it in Alertmanager) so it shows blue on the NOC. Click any number to open its dashboard. Security is in the separate SOC digest.</p>"
  echo "${H}Today's top 3</div>"; cat "$T/top3.html"
  echo "${H}1. Status by area</div>"; cat "$T/areas.html"
  echo "${H}2. Alerts firing now</div>"; cat "$T/alerts.html"
  echo "${H}3. Fired overnight and cleared</div>"; cat "$T/overnight.html"
  echo "${H}4. Certificates and domains - due in the next 30 days</div>"; cat "$T/certs.html"
  echo "${H}5. Key numbers (since yesterday)</div>"; cat "$T/key.html"
  echo "${H}AWS - Juno GPU server (last 24 hours)</div>"; cat "$T/juno.html"
  if [ "$ESTATE_DAY" = 1 ]; then echo "${H}6. Server and laptop estate (week on week)</div>"; cat "$T/estate.html"
  else echo "${H}6. Server and laptop estate</div><p style=\"font-size:12px;color:#777;margin:4px 0\">Week-on-week numbers are in Monday's digest. Live view: <a href=\"$G/d/cabi-hub-service?dtab=estate\">Estate tab</a>.</p>"; fi
  echo "${H}7. Monitoring feeds</div>"; cat "$T/feeds.html"
  echo "<p style=\"margin-top:16px\"><a href=\"$G/d/cabi-hub-noc?dtab=overview\" style=\"background:#1f6feb;color:#fff;padding:6px 12px;border-radius:4px;text-decoration:none\">Open the NOC dashboard</a> &nbsp; <a href=\"$G/d/cabi-hub-health?dtab=overview\">Service Health Overview</a> &middot; <a href=\"$G/d/cabi-hub-noc?dtab=backups\">Backups</a> &middot; <a href=\"$G/d/cabi-hub-service?dtab=estate\">Server Estate</a> &middot; <a href=\"$G/d/cabi-hub-noc?dtab=alerts\">All alerts</a></p>"
  echo "<p style=\"color:#888;font-size:11px;border-top:1px solid #ddd;padding-top:6px\">Sent every weekday at 07:50 by CronJob monitoring/noc-digest. Silenced (acknowledged) alerts are not listed. Critical alerts are also emailed straight away. What each alert means: <a href=\"$RUNBOOK\">CABI alert runbook</a>.</p></div>"
} > "$T/body.html"

# Arial everywhere: Outlook does not pass the outer font down into tables, so put it on every element
sed -i 's/font-family:Segoe UI,Arial,sans-serif;//g; s/style="/style="font-family:Arial,Helvetica,sans-serif;/g' "$T/body.html"
if [ "$MODE" = "--dry-run" ]; then
  cp "$T/body.html" /tmp/noc-digest.html
  echo "== To: $TO"; echo "== Subject: $SUBJ"
  sed 's/<\/tr>/\n/g; s/<\/div>/\n/g; s/<[^>]*>/ /g; s/&middot;/-/g; s/&#9650;/+/g; s/&#9660;/-/g; s/&amp;/\&/g; s/  */ /g' "$T/body.html" | grep -v '^ *$' | head -200
  echo "== HTML written to /tmp/noc-digest.html ($FAIL queries returned no data)"; exit 0
fi
{ printf 'From: CABI NOC <%s>\nTo: %s\nSubject: %s\nMIME-Version: 1.0\nContent-Type: text/html; charset=UTF-8\nContent-Transfer-Encoding: base64\n\n' "$FROM" "$TO" "$SUBJ"; base64 -w 76 "$T/body.html"; } > "$T/mail.eml"
RCPT=(); IFS=',' read -r -a R <<<"$TO"; for x in "${R[@]}"; do RCPT+=(--mail-rcpt "$x"); done
if curl -s --crlf --noproxy "*" --max-time 60 --url "$SMTP" --mail-from "$FROM" "${RCPT[@]}" -T "$T/mail.eml"; then
  echo "NOC digest sent: $STATUS ($NA alerts, $NOV cleared overnight, $FAIL queries with no data)"
else echo "$(date -u +%FT%T) ERROR: sending NOC digest failed" >&2; exit 1; fi

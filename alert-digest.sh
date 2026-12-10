#!/usr/bin/env bash
# Morning alert digest: one email per alert list with every WARNING still outstanding (warnings are no longer
# emailed one by one), plus any CRITICALs still firing as a reminder. Reads Alertmanager's API - changes nothing.
# Runs as CronJob monitoring/alert-digest at 08:05 Mon-Fri (UK time).   Test: ./alert-digest.sh --dry-run
set -uo pipefail
MODE=${1:-}
AM=${ALERTMANAGER_URL:-http://prom-stack-kube-prometheus-alertmanager.monitoring.svc:9093}
SMTP=${SMTP_URL:-smtp://10.10.5.163:25}; FROM=${DIGEST_FROM:-backup@cabi.org}
G=https://internal-grafana.cabi.org
RUNBOOK=${RUNBOOK_URL:-https://claude.ai/artifact/CDstj72Qhyew2cRnBStPYJ}
# receiver (digest + immediate) -> list name | recipients
LISTS='email-digest,email|Kubernetes / applications|s.evans@cabi.org,s.steele@cabi.org,p.barton@cabi.org
infra-digest,infra-email|Infrastructure|s.evans@cabi.org,s.steele@cabi.org,m.sharma@cabi.org
security-digest,security-email|Security|s.evans@cabi.org,s.steele@cabi.org,j.brown@cabi.org,k.duffy@cabi.org'
[ -n "${DIGEST_LISTS:-}" ] && LISTS=$DIGEST_LISTS
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
curl -sf --noproxy "*" --max-time 30 "$AM/api/v2/alerts?active=true&silenced=false&inhibited=false" -o "$T/alerts.json" \
  || { echo "$(date -u +%FT%T) ERROR: cannot read alerts from $AM" >&2; exit 1; }
NOW=$(date +%s); DAY=$(TZ=Europe/London date '+%A %d %B %Y')

while IFS='|' read -r RECV NAME TO; do
  [ -n "$RECV" ] || continue
  jq --arg r "$RECV" --argjson now "$NOW" '
    ($r | split(",")) as $rs
    | [ .[] | select(any(.receivers[]?.name; IN($rs[])))
        | select(.labels.severity == "warning" or .labels.severity == "critical")
        | . as $a | ($a.labels) as $l
        | { name: $l.alertname, sev: $l.severity,
            where: (($l.hostname // (if $l.server then $l.server + (if $l.job_name then " - " + $l.job_name else "" end) else null end)
                    // $l.repo // $l.host // (if $l.pod then $l.namespace + "/" + $l.pod else null end)
                    // (if $l.deployment then $l.namespace + "/" + $l.deployment else null end) // $l.node
                    // (($l.instance // "") | sub("^https?://"; "") | sub(":[0-9]+$"; "") | select(. != ""))
                    // $l.namespace // $l.name // "-") + (if $l.volume then " " + $l.volume else "" end)),
            what: ($a.annotations.summary // $a.annotations.message // ""), desc: ($a.annotations.description // ""),
            age: ($now - ($a.startsAt | sub("\\.[0-9]+"; "") | fromdateiso8601)) } ]
    | sort_by(.sev != "critical", .name, -.age)' "$T/alerts.json" > "$T/list.json"
  N=$(jq length "$T/list.json"); NC=$(jq '[.[] | select(.sev=="critical")] | length' "$T/list.json")
  NN=$(jq '[.[] | select(.age < 86400)] | length' "$T/list.json")
  [ "$N" -gt 0 ] || { echo "$NAME: nothing outstanding - no email"; continue; }
  SUBJ="[Digest] $NAME alerts - $N outstanding ($NC critical, $NN new in 24h) - $DAY"
  jq -r --arg name "$NAME" --arg day "$DAY" --arg g "$G" --arg rb "$RUNBOOK" '
    def esc: tostring | gsub("&";"&amp;") | gsub("<";"&lt;") | gsub(">";"&gt;");
    def age: if . < 3600 then "\((./60)|floor)m" elif . < 172800 then "\((./3600)|floor)h" else "\((./86400)|floor) days" end;
    def dash: if test("^Windows") then "cabi-windows" elif test("^(Veeam|AksBackup|LonghornBackup|EtcdBackup)") then "cabi-backups"
      elif test("^Wug") then "cabi-wug" elif test("^UptimeRobot") then "cabi-uptimerobot" elif test("^VMware") then "cabi-vmware"
      elif test("^Ms") then "cabi-ms-security" elif test("^Faz") then "cabi-fortianalyzer" elif test("^(FortiClient|Ems)") then "cabi-forticlient"
      elif test("^TrendVisionOne") then "cabi-tv1" elif test("^(Aks|AKS)") then "cabi-aks-health" elif test("^(Site|Nginx)") then "cabi-nginx"
      elif test("^App") then "cabi-seq" else "cabi-k8s-health" end;
    "<div style=\"font-family:Segoe UI,Arial,sans-serif;font-size:13px;color:#222;max-width:950px\">",
    "<div style=\"font-size:18px;font-weight:bold\">\($name) alerts - morning digest</div>",
    "<div style=\"color:#555;margin-bottom:10px\">\($day) &middot; <b>\(length)</b> outstanding &middot; <b>\([.[]|select(.sev=="critical")]|length)</b> critical &middot; <b>\([.[]|select(.age<86400)]|length)</b> new in the last 24 hours (marked NEW). Warnings are only sent in this digest; criticals are also emailed straight away.</div>",
    (group_by(.name) | sort_by((map(select(.sev=="critical"))|length) == 0, .[0].name)[] |
      "<div style=\"margin:14px 0 4px;font-weight:bold;font-size:14px\">\(.[0].name) <span style=\"font-weight:normal;color:#777\">(\(length))</span> &nbsp;<a href=\"\($g)/d/\(.[0].name | dash)\" style=\"font-size:12px;font-weight:normal\">dashboard</a></div>",
      "<table cellspacing=\"0\" style=\"border-collapse:collapse;width:100%;font-size:12px;table-layout:fixed\"><col style=\"width:80px\"><col style=\"width:200px\"><col><col style=\"width:70px\">",
      (.[] | "<tr style=\"vertical-align:top\"><td style=\"padding:4px 8px;border-bottom:1px solid #eee;width:70px\"><span style=\"color:#fff;background:\(if .sev=="critical" then "#c0392b" else "#e67e22" end);padding:1px 5px;border-radius:3px;font-size:10px\">\(.sev|ascii_upcase)</span>\(if .age < 86400 then " <b style=\"color:#1f6feb;font-size:10px\">NEW</b>" else "" end)</td><td style=\"padding:4px 8px;border-bottom:1px solid #eee;white-space:nowrap\"><b>\(.where|esc)</b></td><td style=\"padding:4px 8px;border-bottom:1px solid #eee\">\(.what|esc)\(if .desc != "" then "<br><span style=\"color:#777\">\(.desc|esc)</span>" else "" end)</td><td style=\"padding:4px 8px;border-bottom:1px solid #eee;white-space:nowrap;color:#555\">\(.age|age)</td></tr>"),
      "</table>"),
    "<p style=\"margin-top:16px\"><a href=\"\($g)/d/cabi-alerts\" style=\"background:#1f6feb;color:#fff;padding:6px 12px;border-radius:4px;text-decoration:none\">Open the Alerts dashboard</a></p>",
    "<p style=\"color:#888;font-size:11px;border-top:1px solid #ddd;padding-top:6px\">Sent every weekday at 08:05 by CronJob monitoring/alert-digest. Silenced and suppressed alerts are not listed. What each alert means and what to do: <a href=\"\($rb)\">CABI alert runbook</a>.</p></div>"
  ' "$T/list.json" > "$T/body.html"
  if [ "$MODE" = "--dry-run" ]; then echo "== To: $TO"; echo "== Subject: $SUBJ"; sed 's/<[^>]*>/ /g; s/  */ /g' "$T/body.html" | grep -v '^ *$' | head -40; continue; fi
  { printf 'From: CABI Monitoring <%s>\nTo: %s\nSubject: %s\nMIME-Version: 1.0\nContent-Type: text/html; charset=UTF-8\nContent-Transfer-Encoding: base64\n\n' "$FROM" "$TO" "$SUBJ"; base64 -w 76 "$T/body.html"; } > "$T/mail.eml"
  # --crlf turns the LF line endings into the CRLF that SMTP needs
  RCPT=(); IFS=',' read -r -a R <<<"$TO"; for r in "${R[@]}"; do RCPT+=(--mail-rcpt "$r"); done
  curl -s --crlf --noproxy "*" --max-time 60 --url "$SMTP" --mail-from "$FROM" "${RCPT[@]}" -T "$T/mail.eml" \
    && echo "$NAME: sent ($N alerts)" || echo "$(date -u +%FT%T) ERROR: sending $NAME digest failed" >&2
done <<<"$LISTS"

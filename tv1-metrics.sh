#!/usr/bin/env bash
# Trend Vision One (EU) -> Pushgateway (job="tv1"). Read-only API key (role Grafana-RO).
# Workbench alerts (30 days), endpoint agents (Endpoint Security inventory), high/critical observed attack techniques (24h).
# Credentials: tv1.env (TV1_API_KEY, optional TV1_URL, default https://api.eu.xdr.trendmicro.com)
#   ~/scripts/tv1-metrics.sh --dry-run
# Runs as CronJob monitoring/tv1-collector every 15 minutes.
set -uo pipefail
umask 077
. "${CABI_ENV_DIR:-$HOME/.config/cabi}/tv1.env"
MODE=${1:-}
U=${TV1_URL:-https://api.eu.xdr.trendmicro.com}
PG="${PUSHGATEWAY_URL:-http://$(kubectl -n monitoring get svc pushgateway -o jsonpath='{.spec.clusterIP}'):9091}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
warn() { echo "$(date -u +%FT%T) WARNING: $*" >&2; }
get() {  # get <full url> [TMV1-Filter value] -> body on stdout
  local c
  if [ -n "${2:-}" ]; then
    c=$(curl -s --max-time 90 -o "$T/out" -w '%{http_code}' -H @<(printf 'Authorization: Bearer %s\n' "$TV1_API_KEY") -H 'Accept: application/json' -H "TMV1-Filter: $2" "$1")
  else
    c=$(curl -s --max-time 90 -o "$T/out" -w '%{http_code}' -H @<(printf 'Authorization: Bearer %s\n' "$TV1_API_KEY") -H 'Accept: application/json' "$1")
  fi
  [ "$c" = 200 ] || { warn "GET ${1%%\?*} -> HTTP $c $(jq -c '.error.message // .message // empty' "$T/out" 2>/dev/null | head -c 150)"; return 1; }
  cat "$T/out"; }
pages() {  # pages <url> <outfile> <max pages> [filter] : follow nextLink
  local url=$1 n=0 R
  while [ -n "$url" ] && [ "$n" -lt "$3" ]; do
    R=$(get "$url" "${4:-}") || return 1
    jq -c '.items[]?' <<<"$R" >> "$2"
    url=$(jq -r '.nextLink // empty' <<<"$R"); n=$((n + 1))
  done; }
NOW=$(date +%s); S30=$(date -u -d '30 days ago' +%Y-%m-%dT%H:%M:%SZ); S24=$(date -u -d '24 hours ago' +%Y-%m-%dT%H:%M:%SZ); E=$(date -u +%Y-%m-%dT%H:%M:%SZ)
OK=1; : > "$T/al.jsonl"; : > "$T/ep.jsonl"; : > "$T/oat.jsonl"; OATTOTAL=-1
pages "$U/v3.0/workbench/alerts?startDateTime=$S30&endDateTime=$E&dateTimeTarget=createdDateTime&orderBy=createdDateTime%20desc&top=200" "$T/al.jsonl" 20 || OK=0
pages "$U/v3.0/endpointSecurity/endpoints?top=1000" "$T/ep.jsonl" 20 || OK=0
# observed attack techniques: high/critical only (there are ~100k info-level events a day)
if R=$(get "$U/v3.0/oat/detections?detectedStartDateTime=$S24&detectedEndDateTime=$E&top=200" "riskLevel eq 'high' or riskLevel eq 'critical'"); then
  OATTOTAL=$(jq -r '.totalCount // (.items | length)' <<<"$R"); jq -c '.items[]?' <<<"$R" >> "$T/oat.jsonl"
fi

M="$T/m"
jq -n -r --argjson now "$NOW" --argjson oattotal "$OATTOTAL" \
   --slurpfile al "$T/al.jsonl" --slurpfile ep "$T/ep.jsonl" --slurpfile oat "$T/oat.jsonl" '
  def esc: tostring | gsub("[\r\n\t]";" ") | gsub("\\\\";"\\\\") | gsub("\"";"\\\"");
  def nn: if . == "" or . == null then "(none)" else . end;
  def ts: if (. // "") == "" then 0 else (tostring | .[0:19] | strptime("%Y-%m-%dT%H:%M:%S") | mktime) end;
  def sev: ascii_downcase;
  # ---- Workbench alerts
  ($al | map({id, sev: (.severity // "unknown" | sev), score: (.score // 0), model: (.model // ""), status: (.status // ""),
      inv: (.investigationStatus // ""), result: (.investigationResult // ""), link: (.workbenchLink // ""), t: (.createdDateTime | ts),
      hosts: ([.impactScope.entities[]? | select(.entityType == "host") | (.entityValue.name // .entityValue | tostring)] | unique),
      accts: ([.impactScope.entities[]? | select(.entityType == "account") | (.entityValue | tostring)] | unique),
      open: ((.status // "") == "Open")}) ) as $a |
  "tv1_alerts_30d_total \($a | length)",
  ($a | group_by([.sev, .status])[] | "tv1_alerts_30d{severity=\"\(.[0].sev)\",status=\"\(.[0].status|nn|esc)\"} \(length)"),
  ($a | map(select(.t > $now - 86400)) | group_by(.sev)[] | "tv1_alerts_24h{severity=\"\(.[0].sev)\"} \(length)"),
  ($a | map(select(.open)) | group_by(.sev)[] | "tv1_alerts_open{severity=\"\(.[0].sev)\"} \(length)"),
  ($a | group_by(.model) | map({m: .[0].model, n: length, s: (map(.score) | max)}) | sort_by(-.n) | .[0:25][] | "tv1_alerts_by_model_30d{model=\"\(.m|esc)\",max_score=\"\(.s)\"} \(.n)"),
  ($a | [.[] | .hosts[]] | group_by(.) | map({h: .[0], n: length}) | sort_by(-.n) | .[0:25][] | "tv1_alerts_by_host_30d{hostname=\"\(.h|esc)\"} \(.n)"),
  ($a | .[0:300][] | "tv1_alert{id=\"\(.id|esc)\",severity=\"\(.sev)\",score=\"\(.score)\",model=\"\(.model|.[0:150]|esc)\",status=\"\(.status|nn|esc)\",investigation=\"\(.inv|nn|esc)\",result=\"\(.result|nn|esc)\",hosts=\"\(.hosts | join(", ") | .[0:150] | nn | esc)\",accounts=\"\(.accts | join(", ") | .[0:150] | nn | esc)\",link=\"\(.link|esc)\"} \(.t)"),
  # ---- Endpoints
  ($ep | map({name: (.endpointName // ""), type: (.type // ""), os: (.osName // ""), plat: (.osPlatform // ""), ver: (.agentVersion // ""),
      verst: (.agentVersionStatus // ""), policy: (.securityPolicy // ""), iso: (.isolationStatus // "off"),
      epp: ((.eppAgent.productNames // []) | length > 0), eppst: (.eppAgent.status // ""), comp: (.eppAgent.componentVersion // ""),
      sens: (.edrSensor.connectivity // ""), sensst: (.edrSensor.status // ""),
      t: ([(.eppAgent.lastConnectedDateTime | ts), (.edrSensor.lastConnectedDateTime | ts)] | max)}
    | . + {problems: [
        (if .sens != "" and .sens != "connected" then "Sensor disconnected" else empty end),
        (if .sensst == "disabled" then "Sensor disabled" else empty end),
        (if .epp and (.eppst | IN("on","enabled","normal","online") | not) and .eppst != "" then "Protection \(.eppst)" else empty end),
        (if .epp and .comp == "outdatedVersion" then "Components out of date" else empty end),
        (if .verst | test("(?i)outdated|old|end") then "Agent out of date" else empty end),
        (if .iso != "off" then "Isolated" else empty end)]}) ) as $e |
  "tv1_endpoints_total \($e | length)",
  ($e | group_by(.type)[] | "tv1_endpoints_by_type{type=\"\(.[0].type|nn|esc)\"} \(length)"),
  ($e | group_by(.sens)[] | "tv1_endpoints_by_sensor{connectivity=\"\(.[0].sens|nn|esc)\"} \(length)"),
  ($e | group_by([.epp, .eppst])[] | "tv1_endpoints_by_protection{protection=\"\(if .[0].epp then (.[0].eppst|nn) else "sensor only" end | esc)\"} \(length)"),
  ($e | group_by(.os)[] | "tv1_endpoints_by_os{os=\"\(.[0].os|nn|.[0:60]|esc)\"} \(length)"),
  ($e | group_by(.ver)[] | "tv1_endpoints_by_agent_version{version=\"\(.[0].ver|nn|esc)\"} \(length)"),
  ($e | group_by(.policy)[] | "tv1_endpoints_by_policy{policy=\"\(.[0].policy|nn|esc)\"} \(length)"),
  ([$e[] | .problems[]] | group_by(.)[] | "tv1_problem_endpoints{problem=\"\(.[0]|esc)\"} \(length)"),
  "tv1_endpoints_with_problems \([$e[] | select(.problems | length > 0)] | length)",
  ($e[] | "tv1_endpoint_last_seen_timestamp{hostname=\"\(.name|esc)\",type=\"\(.type|nn|esc)\",os=\"\(.os|nn|.[0:60]|esc)\",agent=\"\(.ver|nn|esc)\",policy=\"\(.policy|nn|esc)\",sensor=\"\(.sens|nn|esc)\",protection=\"\(if .epp then (.eppst|nn) else "sensor only" end|esc)\",problems=\"\(.problems | join(", ") | nn | esc)\"} \(.t)"),
  # ---- Observed attack techniques (high/critical, 24h)
  (if $oattotal >= 0 then "tv1_oat_high_24h \($oattotal)" else empty end),
  ($oat | map({h: (.detail.endpointHostName // .entityName // ""), f: (.filters // [])[]} | {h, name: .f.name, risk: (.f.riskLevel // ""), tech: ((.f.mitreTechniqueIds // []) | join(" "))})
    | (group_by([.name, .risk]) | map({name: .[0].name, risk: .[0].risk, tech: .[0].tech, n: length, e: ([.[].h] | unique | length)}) | sort_by(-.n) | .[0:30][]
        | "tv1_oat_top_24h{filter=\"\(.name|esc)\",risk=\"\(.risk|nn)\",mitre=\"\(.tech|nn|esc)\",endpoints=\"\(.e)\"} \(.n)"),
      (group_by(.h) | map({h: .[0].h, n: length}) | sort_by(-.n) | .[0:20][] | "tv1_oat_by_host_24h{hostname=\"\(.h|nn|esc)\"} \(.n)"))
' > "$M" 2>"$T/jqerr" || { warn "could not build metrics: $(head -c 300 "$T/jqerr")"; OK=0; }
[ "$OK" = 1 ] || : > "$M"
echo "tv1_up $OK" >> "$M"
echo "tv1_collector_last_run_timestamp $(date +%s)" >> "$M"
LC_ALL=C sort -u -o "$M" "$M"
awk '{k=$0; sub(/ [^ ]+$/, "", k); if (!seen[k]++) print}' "$M" > "$M.2" && mv "$M.2" "$M"
if [ "$MODE" = "--dry-run" ]; then grep -v -E '^tv1_(alert|endpoint_last_seen_timestamp)\{' "$M"; grep -E '^tv1_alert\{' "$M" | head -3; grep '^tv1_endpoint_last_seen' "$M" | head -3
  echo "== read: $(wc -l < "$T/al.jsonl") alerts, $(wc -l < "$T/ep.jsonl") endpoints, $(wc -l < "$T/oat.jsonl") high/critical OAT; epp status values: $(jq -sc 'map(.eppAgent.status) | unique' "$T/ep.jsonl"); agentVersionStatus values: $(jq -sc 'map(.agentVersionStatus) | unique' "$T/ep.jsonl")" >&2; exit 0; fi
CODE=$(curl -s --max-time 30 -o "$T/resp" -w '%{http_code}' -X "$([ "$OK" = 1 ] && echo PUT || echo POST)" --data-binary @"$M" "$PG/metrics/job/tv1")
case "$CODE" in 2*) ;; *) warn "push to Pushgateway failed (HTTP $CODE): $(head -c 300 "$T/resp")";; esac

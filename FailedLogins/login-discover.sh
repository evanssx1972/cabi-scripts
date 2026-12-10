#!/usr/bin/env bash
# login-discover.sh - read-only check of what failed-login data we can get, before building the "Failed logins" dashboard.
# Run on kubernetes-master-01:  bash login-discover.sh
# Uses the existing keys in ~/.config/cabi (mssecurity.env, faz.env). Prints COUNTS and CATEGORIES only -
# no usernames or IP addresses - so the output is safe to paste back.
set -uo pipefail
E=${CABI_ENV_DIR:-$HOME/.config/cabi}; T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
command -v jq >/dev/null || { echo "jq is required"; exit 1; }

echo "########## 1. Already in Prometheus (AD / Windows / Trend / other login-related metrics)"
PROM="http://$(kubectl -n monitoring get svc prom-stack-kube-prometheus-prometheus -o jsonpath='{.spec.clusterIP}'):9090"
curl -s --max-time 30 "$PROM/api/v1/label/__name__/values" | jq -r '.data[]' \
  | grep -iE '^ad_|kerberos|logon|login|lockout|auth_fail|failed_auth|signin|sign_in|badpw|bad_password|ntlm|4625|4771|4740' | sed 's/^/  /' | head -60
echo "  -- Trend OAT detections (24h) that look login-related:"
curl -s --max-time 30 "$PROM/api/v1/query" --data-urlencode 'query=tv1_oat_top_24h' \
  | jq -r '.data.result[] | .metric.filter' | grep -iE 'logon|login|brute|password|credential|kerberos|auth|spray' | sort -u | sed 's/^/    /' | head -30
echo "  -- AD-related alert rules:"
curl -s --max-time 30 "$PROM/api/v1/rules" | jq -r '.data.groups[].rules[] | select(.type=="alerting") | select(.name|test("^(AD|DC|Kerberos|DomainController)")) | "    \(.name): \(.query)"' | cut -c1-250

echo; echo "########## 2. Entra ID sign-in logs (Microsoft Graph, app in mssecurity.env)"
. "$E/mssecurity.env"
GT=$(curl -s --max-time 30 -X POST "https://login.microsoftonline.com/$MS_TENANT_ID/oauth2/v2.0/token" \
  --data-urlencode grant_type=client_credentials --data-urlencode "client_id=$MS_CLIENT_ID" \
  --data-urlencode client_secret@<(printf '%s' "$MS_CLIENT_SECRET") --data-urlencode "scope=https://graph.microsoft.com/.default" | jq -r '.access_token // empty')
if [ -z "$GT" ]; then echo "  could not get a Graph token"; else
  echo "  app permissions on the token: $(cut -d. -f2 <<<"$GT" | tr '_-' '/+' | base64 -d 2>/dev/null | jq -r '.roles // [] | join(", ")' 2>/dev/null)"
  since=$(date -u -d '24 hours ago' +%FT%TZ)
  code=$(curl -s --max-time 90 -o "$T/si.json" -w '%{http_code}' -H "Authorization: Bearer $GT" \
    "https://graph.microsoft.com/v1.0/auditLogs/signIns?\$filter=createdDateTime%20ge%20$since%20and%20status/errorCode%20ne%200&\$top=999")
  echo "  failed sign-ins last 24h: HTTP $code  (403 = AuditLog.Read.All not granted; 403 'licence' = needs Entra ID P1)"
  if [ "$code" = 200 ]; then
    jq -r '"  rows on first page: \(.value|length)   more pages: \(if ."@odata.nextLink" then "yes" else "no" end)",
      "  by error:", (.value | group_by(.status.errorCode) | map({c: .[0].status.errorCode, r: .[0].status.failureReason, n: length}) | sort_by(-.n) | .[0:15][] | "    \(.n)\t\(.c)\t\(.r[0:90])"),
      "  by country:", (.value | group_by(.location.countryOrRegion) | map("\(length) \(.[0].location.countryOrRegion // "?")") | join(", ") | "    " + .),
      "  by app:", (.value | group_by(.appDisplayName) | map({a: .[0].appDisplayName, n: length}) | sort_by(-.n) | .[0:10] | map("\(.n) \(.a)") | join(", ") | "    " + .),
      "  distinct users: \(.value | map(.userPrincipalName) | unique | length)   distinct IPs: \(.value | map(.ipAddress) | unique | length)",
      "  fields: \(.value[0] | keys | join(","))"' "$T/si.json"
  else head -c 300 "$T/si.json"; echo; fi
fi

echo; echo "########## 3. FortiGate logs in FortiAnalyzer (VPN / admin / user auth failures, last 24h)"
. "$E/faz.env"; read -r -a COPTS <<<"${FAZ_CURL_OPTS:--k}"
rpc() { curl -s "${COPTS[@]}" --max-time 120 -H "Authorization: Bearer $FAZ_API_KEY" -H "Content-Type: application/json" -X POST "$FAZ_URL/jsonrpc" -d "$1"; }
export TZ=${FAZ_TZ:-Europe/London}; S=$(date -d '24 hours ago' '+%Y-%m-%d %H:%M:%S'); EN=$(date '+%Y-%m-%d %H:%M:%S')
for A in ${FAZ_LOGIN_ADOMS:-root}; do
 for F in 'logdesc~"fail"' 'action=="ssl-login-fail"' 'subtype=="vpn"'; do
  R=$(rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch" --arg s "$S" --arg e "$EN" --arg f "$F" \
     '{jsonrpc:"2.0",id:1,method:"add",params:[{url:$u,apiver:3,logtype:"event",device:[{devid:"All_FortiGate"}],"time-order":"desc","time-range":{start:$s,end:$e},filter:$f}]}')")
  TID=$(jq -r '.result.tid // empty' <<<"$R")
  [ -n "$TID" ] || { echo "  [$A] filter $F: could not start: $(jq -c '.error // .result' <<<"$R" | head -c 200)"; continue; }
  P=0; for i in $(seq 1 45); do G=$(rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch/$TID" '{jsonrpc:"2.0",id:2,method:"get",params:[{url:$u,apiver:3,offset:0,limit:1}]}')")
    P=$(jq -r '.result.percentage // 0' <<<"$G"); [ "$P" = 100 ] && break; sleep 2; done
  TOT=$(jq -r '.result."total-count" // 0' <<<"$G"); echo "  [$A] filter $F: $TOT events (search ${P}%)"
  : > "$T/faz.jsonl"; off=0
  while [ "$off" -lt "$TOT" ] && [ "$off" -lt 5000 ]; do
    rpc "$(jq -cn --arg u "/logview/adom/$A/logsearch/$TID" --argjson o "$off" '{jsonrpc:"2.0",id:3,method:"get",params:[{url:$u,apiver:3,offset:$o,limit:1000}]}')" | jq -c '.result.data[]?' >> "$T/faz.jsonl"; off=$((off+1000)); done
  [ -s "$T/faz.jsonl" ] && jq -rs 'group_by([.devname, .subtype, .logdesc, .action, .status]) | map({k: "\(.[0].devname) | \(.[0].subtype) | \(.[0].logdesc) | action=\(.[0].action // "") | status=\(.[0].status // "")", n: length}) | sort_by(-.n) | .[0:25][] | "    \(.n)\t\(.k)"' "$T/faz.jsonl"
  [ -s "$T/faz.jsonl" ] && echo "    fields: $(jq -sc 'map(keys) | add | unique | join(",")' "$T/faz.jsonl" | head -c 700)"
 done
done
echo; echo "== done"

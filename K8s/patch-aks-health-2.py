#!/usr/bin/env python3
"""aks-health-summary.sh fixes (13 Nov 2026):
 1. CronJobs that run every few months (e.g. quarterly '0 8 1 1,4,7,10 *') were expected monthly (32d) -> flagged DEGRADED.
    The expected interval is now worked out from the month field: largest gap between run months + 2 days
    (quarterly = 95d, twice a year = 186d, yearly = 368d). Other schedules unchanged.
 2. Hosts that have no TLS section on their Ingress (HTTP-only by design, e.g. ingest.cabi.org) were checked over HTTPS,
    hit the ingress controller's fake certificate and reported FAILED. They are now checked over HTTP (port 80) and
    reported OK unless port 80 does not answer or returns 5xx. Hosts that DO have TLS configured are still checked over HTTPS.
  python3 patch-aks-health-2.py            show the changes (writes nothing)
  python3 patch-aks-health-2.py --apply    back up the script, then write the changes"""
import os, sys, difflib, shutil, time
P = os.path.expanduser(sys.argv[2] if len(sys.argv) > 2 and sys.argv[1] == "--file" else "~/scripts/aks-health-summary.sh")
if "--file" in sys.argv: P = os.path.expanduser(sys.argv[sys.argv.index("--file") + 1])
src = open(P).read(); s = src; notes = []

def rep(old, new, what):
    global s
    if new.strip() and new in s: notes.append(f"{what}: already done"); return
    if old not in s: notes.append(f"{what}: COULD NOT FIND the code to change - skipped"); return
    s = s.replace(old, new, 1)

# 1. CronJob interval from the month field
rep('''          elif $f[2] != "*" or $f[3] != "*" then 2764800''',
'''          elif $f[3] != "*" then
              # runs only in some months (quarterly, twice a year, ...): largest gap between run months + 2 days
              ([$f[3] | split(",")[] | (split("/") as $p | ($p[1] // "1" | tonumber) as $st
                  | (if $p[0] == "*" then [1, 12] elif ($p[0] | test("-")) then ($p[0] | split("-") | map(tonumber))
                     else [($p[0] | tonumber), (if $p[1] then 12 else ($p[0] | tonumber) end)] end) as $r
                  | range($r[0]; $r[1] + 1; $st))] | unique) as $m
              | (if ($m | length) < 2 then 12
                 else ([range(1; $m | length) as $i | $m[$i] - $m[$i - 1]] + [$m[0] + 12 - $m[-1]] | max) end) as $gap
              | ($gap * 31 + 2) * 86400
          elif $f[2] != "*" then 2764800''', "CronJob month-aware interval")
rep('''# interval (worked out from the schedule: daily = 26h, weekly = 8d, monthly = 32d)''',
    '''# interval (worked out from the schedule: daily = 26h, weekly = 8d, monthly = 32d, quarterly = 95d, yearly = 368d)''', "CronJob comment")

# 2. HTTP-only hosts
rep('''SITE_DNS_SERVER=''           # e.g.''',
    '''SITE_HTTP_ONLY_CHECK=true    # hosts with no TLS on their Ingress are checked over HTTP (port 80) instead of HTTPS
SITE_DNS_SERVER=''           # e.g.''', "HTTP-only setting")
rep('''    where="$ip (elsewhere)"; [[ " $SITE_LB_IPS " == *" $ip "* ]] && where="$ip (this cluster)"
''', '''    where="$ip (elsewhere)"; [[ " $SITE_LB_IPS " == *" $ip "* ]] && where="$ip (this cluster)"
    if [[ $SITE_HTTP_ONLY_CHECK == true ]]; then   # no TLS section for this host on any Ingress -> HTTP-only by design
        local t tls=false
        for t in $SITE_TLS_HOSTS; do
            if [[ $t == "$h" ]] || [[ $t == \\*.* && $h == *"${t#\\*}" && ${h%"${t#\\*}"} != *.* ]]; then tls=true; break; fi
        done
        if ! $tls; then
            code=$(curl -s -o /dev/null -w '%{http_code}' --max-time "$SITE_TIMEOUT" --resolve "$h:80:$ip" "http://$h/" 2>/dev/null); code=${code:-000}
            st=OK; note="HTTP only - no TLS configured on its Ingress (checked on port 80)"
            if   [[ $code == 000 ]]; then st=DEGRADED; note="HTTP only - no answer on port 80"
            elif [[ $code == 5* ]];  then st=DEGRADED; note="HTTP only - site returns HTTP $code"; fi
            [[ $where == *elsewhere* && $st != OK ]] && note+=" - DNS doesn't point at this cluster; is the Ingress still needed?"
            printf '%s\\t%s\\t-\\t-\\t%s\\t%s\\t%s\\t%s\\n' "$h" "$where" "none (HTTP)" "$code" "$st" "$note"; return
        fi
    fi
''', "HTTP-only check in site_check")
rep('''    export SITE_LB_IPS SITE_TIMEOUT CERT_WARN_DAYS SITE_DNS_SERVER
''', '''    SITE_TLS_HOSTS=$(jq -r '[.items[] | .spec.tls[]?.hosts[]? // empty] | unique | join(" ")' "$WORK/ing.json")
    export SITE_LB_IPS SITE_TIMEOUT CERT_WARN_DAYS SITE_DNS_SERVER SITE_HTTP_ONLY_CHECK SITE_TLS_HOSTS
''', "TLS host list")
rep('''    record service "Websites" "$SITE_ST" "$N_SITES checked over HTTPS · ''',
    '''    N_SITE_HTTP=$(grep -c 'HTTP only' <<<"$SITE_ALL")
    record service "Websites" "$SITE_ST" "$N_SITES checked ($N_SITE_HTTP HTTP-only) · ''', "Websites summary line")

for n in notes: print("NOTE:", n)
if s == src: print("Nothing to change."); sys.exit(0)
sys.stdout.writelines(difflib.unified_diff(src.splitlines(True), s.splitlines(True), "before", "after", n=1))
if "--apply" in sys.argv:
    b = P + ".bak-" + time.strftime("%Y%m%d-%H%M"); shutil.copy2(P, b)
    open(P, "w").write(s); print("\nSaved. Backup of the old version:", b)
else:
    print("\nNothing written. Run again with --apply to save these changes.")

#!/usr/bin/env python3
"""Adds an 'Executive team sign-ins' section (and two exec tiles in 'Needs a person today') to the SOC morning digest.
   python3 patch-soc-digest-exec.py [path-to-soc-digest.sh]   (dry run unless --apply, which keeps a backup)
Then: ./install-soc-digest.sh  (updates the ConfigMap and sends a test copy to you)"""
import os, shutil, sys, time
p = next((a for a in sys.argv[1:] if not a.startswith('--')), os.path.expanduser('~/noc/soc-digest/soc-digest.sh'))
s = open(p).read()
if 'login_exec_failures_24h' in s: sys.exit('Already patched: ' + p)
BLOCK = r'''# ---------- 2. Executive team sign-ins (added Dec 2026) - from the failed-logins collector (job="logins", Entra ID) + AD domain controllers
EXEC_RE='(?i)(|.*[^a-z.])(a[.]robinson|c[.]mcnamara|d[.]elger|d[.]croft|g[.]pitts|l[.]kimutai|l[.]copsey|p[.]ombonyo|s[.]brannan|s[.]holmes|u[.]kuhlmann)(|@.*)'
: > "$T/exec.html"
XF=$(q 'login_exec_failures_24h{job="logins"}'); XR=$(q 'login_exec_risky_24h{job="logins"}'); XI=$(q 'login_exec_ips_24h{job="logins"}')
XC=$(q 'login_exec_countries_24h{job="logins"}'); XL=$(q 'login_exec_last_failure_timestamp{job="logins"}')
XRE=$(q 'login_exec_recent_failure{job="logins"}'); XAD=$(q "addc_recent_failed_logons{job=\"ad-dc\",account=~\"$EXEC_RE\"}")
for v in XF XR XI XC XL XRE XAD; do [ -n "${!v}" ] || printf -v "$v" '%s' '[]'; done
if [ "$(jq length <<<"$XF")" -eq 0 ]; then
  echo '<p style="color:#c0392b"><b>No executive team data</b> - the failed-logins collector has not reported (or Entra ID is not connected). Check the Failed logins dashboard.</p>' > "$T/exec.html"; FAIL=$((FAIL+1))
else
  jq -r --argjson r "$XR" --argjson i "$XI" --argjson c "$XC" --argjson l "$XL" --argjson re "$XRE" --argjson ad "$XAD" --arg url "$G/d/cabi-failed-logins" '
    def esc: tostring | gsub("&";"&amp;") | gsub("<";"&lt;") | gsub(">";"&gt;");
    def val($a; $u): ([$a[] | select(.metric.user == $u) | .value[1] | tonumber] | first) // 0;
    def when: floor | strflocaltime("%a %d %b %H:%M");
    def risky: test("MFA failed|Blocked by|Locked out|External security");
    def td: "<td style=\"padding:4px 6px;border-bottom:1px solid #eee\">";
    [ .[] | .metric as $m | {name: $m.name, user: $m.user, f: (.value[1]|tonumber), r: val($r; $m.user), ips: val($i; $m.user), cc: val($c; $m.user), last: val($l; $m.user)} ] as $all
    | ($all | map(select(.f > 0)) | sort_by(-.r, -.f)) as $hit
    | ($all | map(select(.f == 0)) | map(.name) | sort) as $clean
    | (if ($hit|length) == 0 and ($ad|length) == 0 then
         "<p style=\"color:#27ae60\"><b>No failed sign-ins</b> for the \($all|length) executive accounts in the last 24 hours.</p>"
       else
         "<p style=\"margin:4px 0;font-size:12px;color:#555\"><b>\($hit|length)</b> of \($all|length) executive accounts had failed Entra ID sign-ins in the last 24 hours. A one-off typo from a known country is normal; <b style=\"color:#c0392b\">MFA failed / blocked</b>, several IPs or an unfamiliar country is not - contact the person. <a href=\"\($url)\">Failed logins dashboard</a></p>",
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
       end)' <<<"$XF" > "$T/exec.html" || { echo '<p style="color:#c0392b">Could not build the executive team section.</p>' > "$T/exec.html"; FAIL=$((FAIL+1)); }
fi

'''
need_anchor = 'Password-spray IPs 24h;'
tiles = ('Exec team failed sign-ins 24h;sum(login_exec_failures_24h{job="logins"});1;5;down;cabi-failed-logins;\n'
         'Exec team MFA failed / blocked 24h;sum(login_exec_risky_24h{job="logins"});1;1;down;cabi-failed-logins;\n')
checks = [need_anchor, '# ---------- 5. Feeds', 'echo "${H}1. Needs a person today</div>"; cat "$T/needs.html"',
          '${H}2. Security alerts firing', '${H}3. Work queues', '${H}4. Security posture', '${H}5. Security feeds']
miss = [c for c in checks if s.count(c) != 1]
if miss: sys.exit('Could not find ' + repr(miss) + ' in ' + p + ' - nothing changed (send me the file)')
i = s.index(need_anchor); s = s[:i] + tiles + s[i:]
s = s.replace('# ---------- 5. Feeds', BLOCK + '# ---------- 5. Feeds', 1)
for a, b in (('5. Security feeds', '6. Security feeds'), ('4. Security posture', '5. Security posture'), ('3. Work queues', '4. Work queues'), ('2. Security alerts firing', '3. Security alerts firing')):
    s = s.replace('${H}' + a, '${H}' + b, 1)
s = s.replace('echo "${H}1. Needs a person today</div>"; cat "$T/needs.html"',
              'echo "${H}1. Needs a person today</div>"; cat "$T/needs.html"\n  echo "${H}2. Executive team - failed sign-ins (24h)</div>"; cat "$T/exec.html"', 1)
s = s.replace('#   2. Security alerts   -', '#   2. Executive team    - failed sign-ins for the 11 exec accounts (Entra ID + AD)\n#   3. Security alerts   -', 1)
if '--apply' not in sys.argv: print('Dry run OK - run again with --apply to change', p); sys.exit()
b = p + '.bak-' + time.strftime('%Y%m%d-%H%M'); shutil.copy2(p, b); open(p, 'w').write(s)
print('Patched', p, '(backup', b + ')')

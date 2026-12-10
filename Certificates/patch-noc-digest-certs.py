#!/usr/bin/env python3
"""Adds "Certificates and domains - due in the next 30 days" to the NOC morning digest (noc-digest.sh).
   python3 patch-noc-digest-certs.py [path/to/noc-digest.sh]      (default ~/scripts/noc-digest.sh; keeps a .bak)
Then reload the digest's ConfigMap (commands printed at the end). Safe to run twice - it does nothing the second time.

The new section lists, every weekday morning:
  * website and redirect certificates expiring within 30 days, or expired in the last 30 days (soonest first)
  * live websites whose certificate a browser rejects (name mismatch / untrusted)
  * domain registrations we are keeping that expire within 30 days
  * a count of sites expired for longer (those stay on the Certificates tab rather than nagging every day)
with product, owner and who supplies the certificate. Anything expired, under 7 days or not trusted makes the digest
"ACTION NEEDED"; anything else due makes it "CHECK"."""
import os, shutil, sys

P = os.path.expanduser(sys.argv[1] if len(sys.argv) > 1 else "~/scripts/noc-digest.sh")
s = open(P).read()
if "cabi-certs-digest" in s:
    sys.exit(f"{P} already has the certificates section - nothing to do.")

SECTION = r'''# ---------- Certificates and domains due in the next 30 days (cabi-certs-digest)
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

'''

edits = [
    ("# ---------- 4. Key numbers (since yesterday)", SECTION + "# ---------- 4. Key numbers (since yesterday)"),
    ('if [ "$AR" -gt 0 ] || [ "$NAC" != "0" ] || [ "$KRED" -gt 0 ]; then',
     'if [ "$AR" -gt 0 ] || [ "$NAC" != "0" ] || [ "$KRED" -gt 0 ] || [ "$CRED" -gt 0 ]; then'),
    ('elif [ "$AA" -gt 0 ] || [ "$KAMB" -gt 0 ] ||', 'elif [ "$AA" -gt 0 ] || [ "$KAMB" -gt 0 ] || [ "$CAMB" -gt 0 ] ||'),
    ('<b>$FDOWN</b> feeds stale</div></div>"', '<b>$FDOWN</b> feeds stale &middot; <b>$NCERT</b> certificates / domains due</div></div>"'),
    ('echo "${H}4. Key numbers (since yesterday)</div>"', 'echo "${H}4. Certificates and domains - due in the next 30 days</div>"; cat "$T/certs.html"\n  echo "${H}5. Key numbers (since yesterday)</div>"'),
    ('echo "${H}5. Server and laptop estate', 'echo "${H}6. Server and laptop estate'),
    ('echo "${H}6. Monitoring feeds</div>"', 'echo "${H}7. Monitoring feeds</div>"'),
]
for old, new in edits:
    if s.count(old) != 1:
        sys.exit(f"Could not find this line exactly once in {P} - nothing changed:\n  {old}")
    s = s.replace(old, new)
shutil.copy(P, P + ".bak")
open(P, "w").write(s)
print(f"Patched {P} (backup {P}.bak). Now test and reload:")
print(f"""  bash -n {P} && {P} --dry-run | sed -n '/4. Certificates/,/5. Key numbers/p'
  kubectl -n monitoring create configmap noc-digest-script --from-file=noc-digest.sh={P} --dry-run=client -o yaml | kubectl apply -f -""")

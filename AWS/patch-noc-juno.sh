#!/usr/bin/env bash
# Adds the AWS Juno GPU server's on/off history to the NOC dashboard and the NOC morning digest.
#  build_noc.py  : new "AWS - Juno GPU server" row: ON/OFF now, when it was turned on, when it was turned off,
#                  hours on in the last 24h, how many times it switched, and an on/off timeline for the last 7 days.
#  noc-digest.sh : new section "AWS - Juno GPU server (last 24 hours)": state now, since when, hours on, and each on/off with its time.
# Data: aws_ec2_instance_running from the AWS collector (every 15 minutes) - times are accurate to about 15 minutes.
# Matches any EC2 instance whose Name tag contains "juno" (change JUNO in both places to narrow it).
# Usage (on kubernetes-master-01):  ./patch-noc-juno.sh            dry run
#                                   ./patch-noc-juno.sh --apply    backs up, edits, applies the rule, re-imports the NOC, updates the digest ConfigMap
set -euo pipefail
APPLY=${1:-}
NOC=$(find ~ -name build_noc.py -not -path '*/backup/*' 2>/dev/null | head -1)
DIG=$(find ~ -name noc-digest.sh -not -path '*/backup/*' 2>/dev/null | head -1)
[ -n "$DIG" ] || { echo "Could not find noc-digest.sh under ~"; exit 1; }
if [ -z "$NOC" ]; then   # build_noc.py lives on the PC (C:\scripts\NOC) - the NOC part is done there; just patch the digest here
  echo "build_noc.py not on this server - NOC dashboard part skipped (use the updated noc-dashboard.json / cabi-noc-rules.yaml from C:\scripts\NOC)"
  NOC=/tmp/no-build-noc.py; echo '# placeholder' > "$NOC"; NOC_SKIP=1
fi
echo "build_noc.py : $NOC"; echo "noc-digest.sh: $DIG"
TS=$(date +%Y%m%d-%H%M); BK=~/grafana-guides/backup; mkdir -p "$BK"
if [ "$APPLY" = "--apply" ]; then [ -n "${NOC_SKIP:-}" ] || cp "$NOC" "$BK/build_noc.py-$TS"; cp "$DIG" "$BK/noc-digest.sh-$TS"; echo "Backups in $BK (*-$TS)"; fi
python3 - "$NOC" "$DIG" "$APPLY" <<'PY'
import sys
noc, dig, apply = sys.argv[1], sys.argv[2], sys.argv[3] == "--apply"
def edit(path, pairs):
    if path.startswith("/tmp/no-build-noc"): return
    s = open(path).read(); new = s; done = []
    for old, rep, label, marker in pairs:
        if marker in new: done.append(f"  already done: {label}"); continue
        if old not in new: sys.exit(f"{path}: could not find the text for '{label}' - file differs from the version I patched; nothing changed")
        new = new.replace(old, rep, 1); done.append(f"  will change : {label}")
    print(path); print("\n".join(done))
    if apply and new != s: open(path, "w").write(new)

NOC_ANCHOR = 'd={"title":"NOC - live alerts"'
NOC_BLOCK = r'''# ---- AWS Juno GPU server on/off (added Dec 2026; data from the AWS collector every 15 minutes)
JUNO = 'aws_ec2_instance_running{job="aws",name=~"(?i).*juno.*"}'
y = max(p["gridPos"]["y"] + p["gridPos"]["h"] for p in P)
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":y,"w":24,"h":2},"options":{"mode":"markdown","content":
  "### AWS - Juno GPU server\nOn/off from the AWS collector (every 15 minutes, so times are to within about 15 minutes). The GPU server costs money while it is on."}})
y += 2
ONOFF=[{"type":"value","options":{"1":{"text":"ON","color":"blue","index":0},"0":{"text":"OFF","color":"#5a5f6a","index":1}}}]
p = stat("", f'max by (name) ({JUNO})', 0, y, 6, 4, [{"color":"#5a5f6a","value":None},{"color":"blue","value":1}], mappings=ONOFF,
         desc="Is the Juno GPU server running right now?", size=(14,30))
p["targets"][0]["legendFormat"] = "{{name}}"; p["options"]["textMode"] = "value_and_name"; p["fieldConfig"]["defaults"]["noValue"] = "no data"
p = stat("Turned on", 'max(aws_ec2_running_since_timestamp{job="aws",name=~"(?i).*juno.*"}) * 1000', 6, y, 4, 4, [{"color":"blue","value":None}],
         unit="dateTimeFromNow", desc="When it was last started. Blank while it is off.", size=(14,22))
p["fieldConfig"]["defaults"]["noValue"] = "(off)"
p = stat("Turned off", f'(max(max_over_time((timestamp({JUNO} == 1))[7d:5m])) * 1000) and on () (max({JUNO}) == 0)', 10, y, 4, 4,
         [{"color":"#5a5f6a","value":None}], unit="dateTimeFromNow", desc="Last time it was seen running before it was stopped (to within ~15 minutes). Blank while it is on.", size=(14,22))
p["fieldConfig"]["defaults"]["noValue"] = "-"
p = stat("Hours on - last 24h", f'avg_over_time((max({JUNO}))[24h:5m]) * 24', 14, y, 5, 4, [{"color":"blue","value":None}], unit="h",
         desc="How long it was running in the last 24 hours.", size=(14,30))
p["fieldConfig"]["defaults"]["decimals"] = 1
stat("Switched on/off - 24h", f'sum(changes((max({JUNO}))[24h:5m])) or vector(0)', 19, y, 5, 4, [{"color":"#5a5f6a","value":None}],
     desc="How many times it was turned on or off in the last 24 hours.", size=(14,30))
y += 4
P.append({"id":nid(),"type":"state-timeline","title":"Juno GPU server - on/off, last 7 days","datasource":PROM,"timeFrom":"7d",
  "gridPos":{"x":0,"y":y,"w":24,"h":4},"description":"Blue = on, grey = off. Hover for the exact times.",
  "targets":[{"refId":"A","datasource":PROM,"expr":f'max by (name) ({JUNO})',"legendFormat":"{{name}}","interval":"5m"}],
  "fieldConfig":{"defaults":{"mappings":ONOFF,"color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"#5a5f6a","value":None},{"color":"blue","value":1}]},
     "custom":{"fillOpacity":80,"lineWidth":0}},"overrides":[]},
  "options":{"showValue":"never","mergeValues":True,"rowHeight":0.8,"legend":{"showLegend":False},"tooltip":{"mode":"single"}}})

'''
edit(noc, [(NOC_ANCHOR, NOC_BLOCK + NOC_ANCHOR, "NOC: AWS Juno GPU server row (state, on/off times, hours on, 7-day timeline)", "AWS Juno GPU server on/off")])

D1_ANCHOR = 'read -r KRED KAMB <<<"$(tiles "$KEY" 86400 "since yesterday" "$T/key.html")"\n'
D1_BLOCK = D1_ANCHOR + r'''# ---------- AWS Juno GPU server: on/off in the last 24h (AWS collector every 15 minutes, so times are to ~15 minutes)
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
'''
D2_ANCHOR = '''  echo "${H}4. Key numbers (since yesterday)</div>"; cat "$T/key.html"\n'''
D2_BLOCK = D2_ANCHOR + '''  echo "${H}AWS - Juno GPU server (last 24 hours)</div>"; cat "$T/juno.html"\n'''
edit(dig, [(D1_ANCHOR, D1_BLOCK, "digest: read the Juno on/off history", "AWS Juno GPU server: on/off"),
           (D2_ANCHOR, D2_BLOCK, "digest: add the 'AWS - Juno GPU server' section after Key numbers", "AWS - Juno GPU server (last 24 hours)")])
PY
[ "$APPLY" = "--apply" ] || { echo; echo "Dry run - nothing changed. Run again with --apply."; exit 0; }
echo "== NOC dashboard"
[ -n "${NOC_SKIP:-}" ] || ( cd "$(dirname "$NOC")" && python3 build_noc.py && kubectl apply -f cabi-noc-rules.yaml )
source ~/.config/cabi/grafana.env
FOLDER=$(curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" https://internal-grafana.cabi.org/api/dashboards/uid/cabi-noc | jq -r '.meta.folderTitle // empty')
[ -n "${NOC_SKIP:-}" ] || ~/scripts/import-dashboard.sh "$(dirname "$NOC")/noc-dashboard.json" "${FOLDER:-General}"
echo "== NOC digest"
bash -n "$DIG" && kubectl -n monitoring create configmap noc-digest-script --from-file=noc-digest.sh="$DIG" --dry-run=client -o yaml | kubectl apply -f -
echo; echo "Done. Preview:  bash $DIG --dry-run | sed -n '/Juno/,/Server and laptop/p'"

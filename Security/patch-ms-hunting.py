#!/usr/bin/env python3
"""Adds "who made the change" to the Microsoft security collector and the MsHighSeverityIncidentOpen alert.
Uses Defender advanced hunting (CloudAppEvents) through Graph runHuntingQuery - needs ThreatHunting.Read.All
(application permission, admin consent) on the Grafana-Security app registration. Without it the lookup is skipped.
Run on kubernetes-master-01:   python3 ~/patch-ms-hunting.py
Backs up the script, patches it, checks the syntax, dry-runs, updates the alert, loads the script and runs the collector."""
import datetime, os, shutil, subprocess, sys

HOME = os.path.expanduser("~")
S = f"{HOME}/scripts/ms-security-metrics.sh"
A = f"{HOME}/scripts/ms-security-alerts.yaml"
stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
s = open(S).read()

if "runHuntingQuery" in s:
    print("collector already patched")
else:
    shutil.copy2(S, f"{S}.bak-{stamp}")

    def rep(old, new):
        global s
        if old not in s: sys.exit("not found in script (nothing changed): " + old[:70])
        s = s.replace(old, new, 1)

    # 1. the hunting query and a function to run it
    rep("OK=1; declare -A SEC", r"""# Defender advanced hunting (needs ThreatHunting.Read.All): Exchange admin changes, with who made them
read -r -d '' KQL <<'KQLEOF'
CloudAppEvents
| where Timestamp > ago(7d)
| where ActionType in~ ("Add-MailboxPermission", "Add-RecipientPermission", "Add-MailboxFolderPermission", "Set-Mailbox", "New-InboxRule", "Set-InboxRule")
| extend P = parse_json(RawEventData)
| mv-apply p = P.Parameters on (summarize Mailbox = take_anyif(tostring(p.Value), tostring(p.Name) == "Identity"),
    Grantee = take_anyif(tostring(p.Value), tostring(p.Name) in ("User", "Trustee", "ForwardingSmtpAddress", "ForwardingAddress", "ForwardTo", "RedirectTo")),
    Rights = take_anyif(tostring(p.Value), tostring(p.Name) == "AccessRights"))
| project Timestamp, ActionType, Actor = tostring(P.UserId), Mailbox, Grantee, Rights
| order by Timestamp desc
| take 200
KQLEOF
hunt() { # token kql outfile -> HTTP status; the result rows go to outfile ([] on failure)
  local code
  code=$(jq -n --arg q "$2" '{Query: $q}' | curl -s --max-time 120 -o "$T/hunt.raw" -w '%{http_code}' -X POST \
         -H "Authorization: Bearer $1" -H "Content-Type: application/json" --data-binary @- "$GRAPH/security/runHuntingQuery")
  if [ "$code" = 200 ]; then jq '.results // []' "$T/hunt.raw" > "$3"; else echo '[]' > "$3"; fi
  echo "$code"; }
echo '[]' > "$T/hunt.json"
OK=1; declare -A SEC""")
    rep("  SEC[alerts_open]=", '  SEC[hunting]=$(hunt "$GT" "$KQL" "$T/hunt.json")\n  SEC[alerts_open]=')

    # 2. match each incident to the change that caused it (same mailbox, up to 48h before)
    rep('''if ok incidents; then jq -r "$JQLIB"\'''', '''if ok incidents; then jq -r --slurpfile H "$T/hunt.json" "$JQLIB"\'''')
    rep("   def boxes:", r'''   def boxlist: [ev[] | select((."@odata.type" // "") | endswith("mailboxEvidence")) | (.primaryAddress // .displayName // empty)] + [ev[] | select((."@odata.type" // "") | endswith("userEvidence")) | uname] | unique;
   def same($m; $i): ($m | tostring | ascii_downcase) as $m | ($i // "" | tostring | ascii_downcase) as $i | $i != "" and ($i == $m or ($m | startswith($i + "@")) or ($i | contains($m | split("@")[0])));
   def hunt_for($mbs; $t): [$H[0][]? | . as $e | select(any($mbs[]; same(.; $e.Mailbox))) | select(($e.Timestamp | ts) as $x | $x <= $t + 3600 and $x >= $t - 172800)] | sort_by(.Timestamp) | last // {};
   def boxes:''')
    rep("reverse | .[0:50][] |", "reverse | .[0:50][] | hunt_for(boxlist; .createdDateTime | ts) as $h |")
    rep(r'''actor=\"\(actors|esc)\"''',
        r'''actor=\"\(actors as $a | if $a != "" then $a else ($h.Actor // "") end | esc)\",grantee=\"\($h.Grantee // "" | .[0:150] | esc)\"''')

    # 3. the changes themselves, for the dashboard
    rep("if ok alerts_open; then", r'''if ok hunting; then jq -r "$JQLIB"'.[0:200][] | "ms_admin_change_timestamp{action=\"\(.ActionType // "" | esc)\",actor=\"\(.Actor // "" | esc)\",target=\"\(.Mailbox // "" | .[0:100] | esc)\",grantee=\"\(.Grantee // "" | .[0:100] | esc)\",rights=\"\(.Rights // "" | esc)\"} \(.Timestamp | ts)"' "$T/hunt.json" >> "$M"; fi
if ok alerts_open; then''')

    open(S, "w").write(s)
    if subprocess.run(["bash", "-n", S]).returncode:
        shutil.copy2(f"{S}.bak-{stamp}", S); sys.exit("syntax error - original script restored")
    print(f"collector patched (backup {S}.bak-{stamp})")

print("\n== dry run (nothing pushed)")
out = subprocess.run([S, "--dry-run"], capture_output=True, text=True)
for line in (out.stdout + out.stderr).splitlines():
    if "Granted Mailbox" in line or "ms_admin_change" in line or "section hunting" in line:
        print("  " + (line.split(',url="')[0] + "..." if ',url="' in line else line)[:220])

# alert wording
a = open(A).read()
a2 = a.replace("max by (id, name, actor, users, mailboxes)", "max by (id, name, actor, grantee, users, mailboxes)")
a2 = a2.replace("{{ if $labels.actor }}By: {{ $labels.actor }}. {{ end }}",
                "{{ if $labels.actor }}Changed by: {{ $labels.actor }}. {{ end }}{{ if $labels.grantee }}Access given to: {{ $labels.grantee }}. {{ end }}")
if a2 != a:
    open(A, "w").write(a2); print("\nalert wording updated")
print(subprocess.run(["kubectl", "apply", "-f", A], capture_output=True, text=True).stdout.strip())

# load the script into the collector (only this key of the shared ConfigMap) and run it once
cm = subprocess.run(["kubectl", "-n", "monitoring", "create", "configmap", "cabi-collector-scripts", f"--from-file=ms-security-metrics.sh={S}",
                     "--dry-run=client", "-o", "yaml"], capture_output=True, text=True).stdout
print(subprocess.run(["kubectl", "patch", "configmap", "cabi-collector-scripts", "-n", "monitoring", "--type", "merge", "--patch-file", "/dev/stdin"],
                     input=cm, capture_output=True, text=True).stdout.strip())
print("\nWaiting 60s for the ConfigMap to reach new pods, then running the collector once...")
subprocess.run(["sleep", "60"])
j = "ms-now-" + datetime.datetime.now().strftime("%H%M%S")
subprocess.run(["kubectl", "-n", "monitoring", "create", "job", "--from=cronjob/ms-security-collector", j])
subprocess.run(["kubectl", "-n", "monitoring", "wait", "--for=condition=complete", f"job/{j}", "--timeout=180s"], capture_output=True)
print(subprocess.run(["kubectl", "-n", "monitoring", "logs", f"job/{j}", "--tail=5"], capture_output=True, text=True).stdout)

#!/usr/bin/env bash
# AI commentary for the CABI morning digests (NOC, SOC, warnings).
#   digest-commentary.sh KIND BODY.html      KIND = noc | soc | alerts:<list name>
# Reads the finished digest HTML, sends its text to the Claude API, and inserts a short engineer's briefing
# at the top of the same file. If there is no API key or the call fails, the file is left exactly as it was,
# so the digest always goes out.
# Env: ANTHROPIC_API_KEY (Secret monitoring/claude-api, optional), CLAUDE_MODEL (default below),
#      COMMENTARY_REDACT=emails|none (default emails: e-mail addresses are replaced before sending),
#      COMMENTARY_OFF=1 to switch it off without removing anything.
set -uo pipefail
KIND=${1:-noc}; BODY=${2:-}
[ -n "$BODY" ] && [ -s "$BODY" ] || { echo "commentary: no digest file" >&2; exit 0; }
[ "${COMMENTARY_OFF:-0}" = 1 ] && exit 0
[ -n "${ANTHROPIC_API_KEY:-}" ] || { echo "commentary: no ANTHROPIC_API_KEY - skipped" >&2; exit 0; }
API=${ANTHROPIC_URL:-https://api.anthropic.com/v1}
MODEL=${CLAUDE_MODEL:-claude-sonnet-4-5}
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT

# digest HTML -> plain text (same conversion as --dry-run), capped so the request stays small
sed 's/<\/tr>/\n/g; s/<\/div>/\n/g; s/<\/p>/\n/g; s/<\/td>/ | /g; s/<[^>]*>/ /g; s/&middot;/-/g; s/&#9650;/up /g; s/&#9660;/down /g; s/&nbsp;/ /g; s/&lt;/</g; s/&gt;/>/g; s/&amp;/\&/g; s/  */ /g' "$BODY" \
  | grep -v '^[ |]*$' | head -c 60000 > "$W/digest.txt"
if [ "${COMMENTARY_REDACT:-emails}" = emails ]; then
  sed -i -E 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/[email]/g' "$W/digest.txt"
fi

case "$KIND" in
  noc)  WHO="the IT Operations engineers (infrastructure: Windows/Linux servers, VMware and Hyper-V, storage, backups (Veeam), network (FortiGate, Meraki), Active Directory, Exchange, Kubernetes, websites)";;
  soc)  WHO="the security engineers (Defender, Entra ID, Trend Vision One, FortiClient EMS, FortiAnalyzer, Nessus, email security)";;
  *)    WHO="the engineers who receive the '${KIND#alerts:}' warnings digest";;
esac
# optional site facts the briefing may rely on (one per line), e.g. "We do not run FortiWeb." - from ConfigMap digest-commentary key facts.txt
FACTS=""; [ -s "${COMMENTARY_FACTS:-/commentary/facts.txt}" ] && FACTS=$'\nKnown facts about CABI you may rely on (do not repeat them unless relevant):\n'"$(head -c 4000 "${COMMENTARY_FACTS:-/commentary/facts.txt}")"
SYSTEM="You write the short briefing at the top of CABI's automated morning monitoring email for $WHO. CABI is an international not-for-profit; IT is a small team, so time matters.
Use only the data in the digest. Never invent hosts, numbers, causes or history. If the cause is not in the data, say what to check, not what happened.
Write in plain British English, short sentences, no jargon beyond what the alerts use. No greeting, no sign-off.
Output ONLY an HTML fragment using these tags and no attributes: <p>, <b>, <ul>, <li>, <br>. Structure:
<p><b>Summary:</b> one or two sentences: overall state today and whether it is better or worse than yesterday where the digest shows that.</p>
<p><b>Do first:</b></p><ul> up to 5 items, most urgent first. Each: what, where (host/service), why it matters, and the first concrete check or action.</ul>
<p><b>Keep an eye on:</b></p><ul> up to 3 items: things trending worse, ageing alerts (open several days), or feeds that are down (their numbers are stale).</ul>
<p><b>Possible noise:</b></p><ul> up to 2 alerts that look like they need a threshold change or a silence rather than a fix, with the reason. Leave this section out if nothing fits.</ul>
Group many alerts of the same kind into one item (for example '12 laptops missing FortiClient'). Keep the whole thing under 250 words.$FACTS"

jq -n --arg m "$MODEL" --arg s "$SYSTEM" --rawfile d "$W/digest.txt" \
  '{model: $m, max_tokens: 1200, system: $s, messages: [{role: "user", content: ("Today'"'"'s digest:\n\n" + $d)}]}' > "$W/req.json"
call() { curl -s --max-time 120 -o "$W/resp.json" -w '%{http_code}' "$API/messages" \
  -H "x-api-key: $ANTHROPIC_API_KEY" -H "anthropic-version: 2023-06-01" -H "content-type: application/json" --data @"$W/req.json"; }
code=$(call)
if [ "$code" = 404 ] || { [ "$code" = 400 ] && grep -qi model "$W/resp.json"; }; then
  # model name retired: use the newest Sonnet the account can see
  NEW=$(curl -s --max-time 30 "$API/models?limit=100" -H "x-api-key: $ANTHROPIC_API_KEY" -H "anthropic-version: 2023-06-01" \
        | jq -r '[.data[]?.id | select(test("sonnet"))][0] // empty')
  if [ -n "$NEW" ]; then echo "commentary: model $MODEL not available, using $NEW (set CLAUDE_MODEL to keep it)" >&2
    jq --arg m "$NEW" '.model = $m' "$W/req.json" > "$W/r2" && mv "$W/r2" "$W/req.json"; code=$(call); fi
fi
for i in 1 2; do [ "$code" = 429 ] || [ "$code" = 529 ] || [ "${code:0:1}" = 5 ] || break; sleep 20; code=$(call); done
[ "$code" = 200 ] || { echo "commentary: API returned $code: $(jq -r '.error.message // empty' "$W/resp.json" 2>/dev/null | head -c 200) - skipped" >&2; exit 0; }
jq -r '[.content[]? | select(.type=="text") | .text] | join("")' "$W/resp.json" > "$W/out.html"
[ -s "$W/out.html" ] || { echo "commentary: empty answer - skipped" >&2; exit 0; }

# keep only the allowed tags, with no attributes
sed -E -i 's/```(html)?//g; s#<(/?)(p|b|ul|li|br)( [^>]*)?/?>#\x01\1\2\x02#g; s#<[^>]*>##g; s#\x01#<#g; s#\x02#>#g' "$W/out.html"
USED=$(jq -r '.model // ""' "$W/resp.json")
{
  echo '<div style="font-family:Arial,Helvetica,sans-serif;font-size:13px;color:#222;max-width:950px;border:1px solid #c9d7f0;border-left:6px solid #1f6feb;background:#f5f8ff;padding:8px 14px;margin:0 0 14px 0">'
  echo '<div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:bold;margin-bottom:2px">Engineer&#39;s briefing</div>'
  sed -E 's#<ul>#<ul style="font-family:Arial,Helvetica,sans-serif;margin:2px 0 6px 0;padding-left:20px">#g; s#<p>#<p style="font-family:Arial,Helvetica,sans-serif;margin:6px 0 2px 0">#g; s#<li>#<li style="font-family:Arial,Helvetica,sans-serif">#g' "$W/out.html"
  echo "<div style=\"font-family:Arial,Helvetica,sans-serif;color:#777;font-size:11px;margin-top:6px\">Written automatically by Claude (${USED:-$MODEL}) from the data in this email. Check the details below before acting.</div></div>"
} > "$W/block.html"
# insert at the top of the email, inside the outer wrapper
{ head -n 1 "$BODY"; cat "$W/block.html"; tail -n +2 "$BODY"; } > "$W/new.html" && cat "$W/new.html" > "$BODY"
echo "commentary: added ($(wc -w < "$W/out.html") words, ${USED:-$MODEL})" >&2
exit 0

#!/usr/bin/env python3
"""k8s-health-alert.sh (24 Nov 2026): the box at the top of the hourly / daily emails gets the NOC/SOC look, to match
the restyled report underneath it: Arial, a coloured bar on the left (red = new or critical, green = only resolved,
blue = daily report), and each list ("New since last check", "Resolved", "Critical issues open now", "All open issues")
as a small table with a coloured status badge. What triggers an email, the subject line and the state files are unchanged.
  python3 patch-health-alert-style.py            show the changes (writes nothing)
  python3 patch-health-alert-style.py --apply    back up the script, then write the changes
  --file PATH                                    other location (default ~/scripts/k8s-health-alert.sh)"""
import os, sys, difflib, shutil, time, subprocess

P = os.path.expanduser(sys.argv[sys.argv.index("--file") + 1] if "--file" in sys.argv else "~/scripts/k8s-health-alert.sh")
src = open(P).read(); new = src; notes = []

def rep(old, newtxt, what):
    global new
    if newtxt.strip() in new: notes.append(f"{what}: already done"); return
    if old not in new: notes.append(f"{what}: COULD NOT FIND the code to change - skipped"); return
    new = new.replace(old, newtxt, 1)

rep('''section() {  # title colour items
  [ -n "$3" ] || return 0
  printf '<p style="margin:6px 0 2px;font-weight:bold;color:%s">%s</p><ul style="margin:0 0 6px 18px;padding:0">' "$2" "$1"
  pretty "$3" | esc | sed 's#.*#<li>&</li>#'; printf '</ul>'
}''',
'''F='font-family:Arial,Helvetica,sans-serif;'      # NOC/SOC email style
section() {  # title colour items -> heading + table: what | name | status badge | detail
  [ -n "$3" ] || return 0
  printf '<div style="%smargin:12px 0 4px;font-size:14px;font-weight:bold;color:%s">%s <span style="font-weight:normal;color:#777777">(%s)</span></div>' "$F" "$2" "$1" "$(count "$3")"
  printf '<table role="presentation" cellspacing="0" cellpadding="0" style="%sborder-collapse:collapse;width:100%%;table-layout:fixed;font-size:12px">' "$F"
  sed '/^$/d' <<<"$3" | awk -F'|' -v c="$2" '
    function esc(s) { gsub(/&/, "\\\\&amp;", s); gsub(/</, "\\\\&lt;", s); gsub(/>/, "\\\\&gt;", s); return s }
    BEGIN { k["COMP"] = "Component"; k["NODE"] = "Node"; k["POD"] = "Pod"; k["VOL"] = "Volume"; k["CERT"] = "Certificate"; k["CHECK"] = "Check"
            td = "padding:4px 6px;border-bottom:1px solid #eeeeee;vertical-align:top;" }
    { kind = ($1 in k) ? k[$1] : $1; extra = ""; for (i = 4; i <= NF; i++) extra = extra (extra != "" ? " " : "") $i
      bc = (c == "#27ae60") ? c : (($3 ~ /^(DEGRADED|UNKNOWN|WARNING)$/) ? "#e67e22" : "#c0392b")   # badge: green if resolved, amber/red by status
      printf "<tr><td style=\\"%swidth:90px;color:#555555\\">%s</td><td style=\\"%swidth:280px\\"><b>%s</b></td>", td, esc(kind), td, esc($2)
      printf "<td style=\\"%swidth:140px\\"><span style=\\"background:%s;color:#ffffff;padding:1px 6px;border-radius:3px;font-size:10px;font-weight:bold\\">%s</span></td>", td, bc, esc($3 != "" ? $3 : "-")
      printf "<td style=\\"%scolor:#555555\\">%s</td></tr>\\n", td, esc(extra) }'
  printf '</table>'
}''', "NOC-style issue tables")

OLD_BANNER_START = '''  BANNER=$( {
    printf '<div style="font-family:Segoe UI,Arial,sans-serif;font-size:14px;border:1px solid #ccc;border-radius:6px;padding:10px 14px;margin:10px 0;background:#fafafa">'
    printf '<div style="font-weight:bold;margin-bottom:4px">%s</div>' "$(echo "$PREFIX" | esc)"
    section "New since last check" "#b42318" "$NEW"
    section "Resolved" "#067647" "$RESOLVED"
    [ "$REASON" = change ] || [ "$REASON" = reminder ] && section "Critical issues open now" "#b42318" "$CRITICAL"
    [ "$REASON" = "daily digest" ] && section "All open issues" "#344054" "$CUR"'''
NEW_BANNER_START = '''  case "$REASON" in
    change)   [ -n "$NEW" ] && BC="#c0392b" || BC="#27ae60"
              HEAD="What changed since the last check: $(count "$NEW") new, $(count "$RESOLVED") resolved" ;;
    reminder) BC="#c0392b"; HEAD="Reminder: $(count "$CRITICAL") critical issue(s) still open" ;;
    *)        BC="#1f6feb"; HEAD="Daily report: $(count "$CUR") open issue(s)" ;;
  esac
  BANNER=$( {
    printf '<div style="%sfont-size:13px;color:#222222;max-width:950px;margin:0 0 16px 0">' "$F"
    printf '<div style="border-left:6px solid %s;padding:6px 12px;background:#f7f9fc"><div style="font-size:16px;font-weight:bold">%s</div>' "$BC" "$(echo "$HEAD" | esc)"
    printf '<div style="color:#555555">Health check on kubernetes-master-01 &middot; %s</div></div>' "$(date -u '+%a %d %b %Y %H:%M UTC')"
    section "New since last check" "#c0392b" "$NEW"
    section "Resolved" "#27ae60" "$RESOLVED"
    [ "$REASON" = change ] || [ "$REASON" = reminder ] && section "Critical issues open now" "#c0392b" "$CRITICAL"
    [ "$REASON" = "daily digest" ] && section "All open issues" "#e67e22" "$CUR"'''
rep(OLD_BANNER_START, NEW_BANNER_START, "NOC-style title bar for the change summary")

rep('''      printf '<p style="margin:10px 0 2px;font-weight:bold">Details for the new issues</p>'
      printf '<pre style="font-family:Consolas,monospace;font-size:12px;background:#f2f4f7;border:1px solid #ddd;padding:8px;white-space:pre-wrap">%s</pre>' "$(printf '%s' "$DETAILS" | esc)"
      printf '<div style="color:#667085;font-size:12px">Saved on kubernetes-master-01: %s</div>' "$(printf '%s' "$DETAIL_FILES" | sed '/^$/d' | tr '\\n' ' ' | esc)"
    fi
    printf '<div style="color:#667085;font-size:12px;margin-top:6px">Hourly checks email only on changes; critical issues repeat every %sh; full report daily. Full report below.</div></div>' "$REMIND_HOURS"''',
'''      printf '<div style="%smargin:12px 0 4px;font-size:14px;font-weight:bold">Details for the new issues</div>' "$F"
      printf '<pre style="font-family:Consolas,monospace;font-size:11px;background:#f5f5f5;border:1px solid #e0e0e0;padding:8px;white-space:pre-wrap">%s</pre>' "$(printf '%s' "$DETAILS" | esc)"
      printf '<div style="color:#888888;font-size:11px">Saved on kubernetes-master-01: %s</div>' "$(printf '%s' "$DETAIL_FILES" | sed '/^$/d' | tr '\\n' ' ' | esc)"
    fi
    printf '<p style="color:#888888;font-size:11px;border-top:1px solid #dddddd;padding-top:6px;margin-top:10px">Hourly checks email only on changes; critical issues repeat every %sh; full report daily. The full report is below.</p></div>' "$REMIND_HOURS"''',
"details box and footer note")

sys.stdout.writelines(difflib.unified_diff(src.splitlines(True), new.splitlines(True), P, P + " (new)", n=1))
print("\n".join(notes) or "all changes found")
if "--apply" not in sys.argv:
    print("\nNothing written. Run again with --apply to back up and write the changes."); sys.exit(0)
if new != src:
    bak = f"{P}.bak-{time.strftime('%Y%m%d-%H%M%S')}"; shutil.copy2(P, bak); open(P, "w").write(new)
    ok = subprocess.run(["bash", "-n", P], capture_output=True, text=True)
    if ok.returncode: shutil.copy2(bak, P); print(f"syntax check FAILED - put the backup back\n{ok.stderr}"); sys.exit(1)
    print(f"{P}: updated (backup {bak}, syntax OK)")

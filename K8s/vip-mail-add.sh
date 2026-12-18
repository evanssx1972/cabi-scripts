#!/usr/bin/env bash
# Add people to the k8s VIP emails on THIS master. Run with sudo on each master.
#   sudo bash vip-mail-add.sh            dry run: shows the current and new settings, changes nothing
#   sudo bash vip-mail-add.sh --apply    backs up, then writes
# Changes:
#   /etc/k8s-vip.conf          MAIL_TO gets the addresses below (existing ones kept). vip-notify.sh reads this file on
#                              every state change, so keepalived does NOT need a reload or restart.
#   /usr/local/bin/k8s-vipcheck  its email could only go to ONE address; now goes to every address in MAIL_TO.
# Rollback: the cp commands printed by --apply.
set -euo pipefail
ADD="s.steele@cabi.org p.barton@cabi.org"
CONF=/etc/k8s-vip.conf; VC=/usr/local/bin/k8s-vipcheck; TS=$(date +%Y%m%d-%H%M)
APPLY=false; [ "${1:-}" = --apply ] && APPLY=true
[ "$(id -u)" = 0 ] || { echo "Run with sudo"; exit 1; }
echo "== $(hostname -s)"
[ -f "$CONF" ] || { echo "$CONF not found - nothing changed"; exit 1; }
CUR=$( . "$CONF" >/dev/null 2>&1; echo "${MAIL_TO:-}" )
NEW=$(printf '%s\n' ${CUR//,/ } $ADD | awk 'NF && !seen[tolower($0)]++' | paste -sd' ')
echo "MAIL_TO now: ${CUR:-<not set>}"
echo "MAIL_TO new: $NEW"
echo "k8s-vipcheck reads $CONF: $(grep -c "k8s-vip.conf" "$VC" 2>/dev/null || true) line(s)"
VC_OLD_RCPT='--mail-rcpt "$MAIL_TO"'
VC_NEW_RCPT='$(for r in ${MAIL_TO//,/ }; do printf -- "--mail-rcpt %s " "$r"; done)'
if grep -qF -- "$VC_OLD_RCPT" "$VC"; then echo "k8s-vipcheck: will send to every address (one --mail-rcpt each)"; VCFIX=true
else echo "k8s-vipcheck: already handles several addresses (or line not found) - left alone"; VCFIX=false; fi
$APPLY || { echo "DRY RUN - nothing changed. Run again with --apply."; exit 0; }

cp -p "$CONF" "$CONF.bak-$TS"
if grep -qE '^[[:space:]]*(export[[:space:]]+)?MAIL_TO=' "$CONF"; then
  sed -i -E "s|^[[:space:]]*(export[[:space:]]+)?MAIL_TO=.*|MAIL_TO=\"$NEW\"|" "$CONF"
else
  printf '\n# VIP email recipients (space-separated)\nMAIL_TO="%s"\n' "$NEW" >> "$CONF"
fi
bash -n "$CONF" || { cp -p "$CONF.bak-$TS" "$CONF"; echo "syntax error - $CONF restored"; exit 1; }
echo "written: $(grep -E '^MAIL_TO=' "$CONF")"
echo "rollback: sudo cp -p $CONF.bak-$TS $CONF"
if $VCFIX; then
  cp -p "$VC" "$VC.bak-$TS"
  python3 - "$VC" "$VC_OLD_RCPT" "$VC_NEW_RCPT" <<'PY'
import sys; f, old, new = sys.argv[1:]; s = open(f).read()
s = s.replace(old, new, 1).replace('echo "To: $MAIL_TO"', 'echo "To: ${MAIL_TO// /, }"', 1); open(f, "w").write(s)
PY
  bash -n "$VC" || { cp -p "$VC.bak-$TS" "$VC"; echo "syntax error - $VC restored"; exit 1; }
  echo "k8s-vipcheck updated. rollback: sudo cp -p $VC.bak-$TS $VC"
fi

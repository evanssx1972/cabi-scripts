#!/usr/bin/env bash
# Installs Prometheus node_exporter on a RHEL MarkLogic server (RHEL 7, 8 or 9) for CABI Grafana.
#   - runs as its own locked-down user 'node_exporter', TCP 9100
#   - only the Kubernetes nodes (Prometheus) may connect: firewalld rule for 10.10.4.0/24
#   - systemd collector watches MarkLogic.service, textfile collector in /var/lib/node_exporter/textfile
# Run as root on each server:   sudo bash install-node-exporter.sh
# No internet on the server? Download node_exporter-<ver>.linux-amd64.tar.gz on another machine, copy it
# next to this script and run it again - it uses the local file if present.
#   - pending updates / reboot needed: /usr/local/sbin/cabi-linux-updates.sh via systemd timer every 6 hours (read-only)
# Re-running is safe (upgrades the binary, rewrites the units, keeps the firewall rule).
set -euo pipefail
VER="${NODE_EXPORTER_VERSION:-1.9.1}"
ALLOW_FROM="${ALLOW_FROM:-10.10.4.0/24}"      # Kubernetes nodes
OPEN_8002="${OPEN_8002:-1}"                   # also allow the same range to MarkLogic's Management API (8002)
PORT=9100
TGZ="node_exporter-${VER}.linux-amd64.tar.gz"
URL="https://github.com/prometheus/node_exporter/releases/download/v${VER}"
HERE="$(cd "$(dirname "$0")" && pwd)"
[ "$(id -u)" = 0 ] || { echo "Run as root (sudo)"; exit 1; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
if [ -f "$HERE/$TGZ" ]; then
  cp "$HERE/$TGZ" "$T/"
  echo "Using local $TGZ"
else
  echo "Downloading node_exporter $VER ..."
  curl -fsSL -o "$T/$TGZ" "$URL/$TGZ"
  curl -fsSL -o "$T/sha256sums.txt" "$URL/sha256sums.txt"
  (cd "$T" && grep " $TGZ\$" sha256sums.txt | sha256sum -c -) || { echo "Checksum FAILED - not installing"; exit 1; }
fi
tar -xzf "$T/$TGZ" -C "$T"

id node_exporter >/dev/null 2>&1 || useradd --system --no-create-home --shell /sbin/nologin node_exporter
systemctl stop node_exporter 2>/dev/null || true
install -m 0755 -o root -g root "$T/node_exporter-${VER}.linux-amd64/node_exporter" /usr/local/bin/node_exporter
command -v restorecon >/dev/null && restorecon -v /usr/local/bin/node_exporter || true
install -d -m 0755 -o node_exporter -g node_exporter /var/lib/node_exporter/textfile

cat > /etc/systemd/system/node_exporter.service <<UNIT
[Unit]
Description=Prometheus node_exporter (CABI Grafana)
Wants=network-online.target
After=network-online.target

[Service]
User=node_exporter
Group=node_exporter
ExecStart=/usr/local/bin/node_exporter \\
  --web.listen-address=:${PORT} \\
  --collector.systemd \\
  --collector.systemd.unit-include=(MarkLogic|node_exporter|sshd|chronyd|ntpd|crond)[.]service \\
  --collector.textfile.directory=/var/lib/node_exporter/textfile \\
  --collector.filesystem.mount-points-exclude=^/(dev|proc|run|sys|var/lib/containers)(\$\$|/)
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
ProtectHome=true
ProtectSystem=full

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now node_exporter

if systemctl is-active --quiet firewalld; then
  for p in $PORT $([ "$OPEN_8002" = 1 ] && echo 8002); do
    RULE="rule family=ipv4 source address=${ALLOW_FROM} port port=${p} protocol=tcp accept"
    firewall-cmd --permanent --query-rich-rule="$RULE" >/dev/null 2>&1 || firewall-cmd --permanent --add-rich-rule="$RULE" >/dev/null
  done
  firewall-cmd --reload >/dev/null
  echo "firewalld: ${ALLOW_FROM} allowed to TCP ${PORT}$([ "$OPEN_8002" = 1 ] && echo ' and 8002')"
else
  echo "WARNING: firewalld is not running - make sure ${ALLOW_FROM} can reach TCP ${PORT} (and 8002) some other way"
fi

# ---------------- update / patch check (textfile collector, every 6 hours) ----------------
cat > /usr/local/sbin/cabi-linux-updates.sh <<'SCRIPT'
#!/usr/bin/env bash
# Writes pending-update facts for node_exporter's textfile collector. Read-only: never installs anything.
set -uo pipefail
OUT=/var/lib/node_exporter/textfile/cabi_updates.prom
TMP=$(mktemp /var/lib/node_exporter/textfile/.cabi_updates.XXXXXX)
PM=$(command -v dnf || command -v yum)
{
  echo "# HELP cabi_linux_updates_check_ok 1 if the package manager could check its repositories"
  # packages with a newer version available
  out=$(timeout 900 "$PM" -q check-update 2>/dev/null); rc=$?
  if [ "$rc" = 0 ] || [ "$rc" = 100 ]; then
    echo "cabi_linux_updates_check_ok 1"
    echo "cabi_linux_updates_pending_packages $(printf '%s\n' "$out" | awk '/^Obsoleting/{exit} NF==3 && $1 ~ /\./ {n++} END{print n+0}')"
    # advisories that apply to installed packages, by type and severity (unique advisory IDs)
    timeout 600 "$PM" -q updateinfo list 2>/dev/null | awk 'NF>=3 {print $1, $2}' | sort -u | awk '
      { t=$2; sev="none"; type=t
        if (t ~ /\/Sec\.?$/) { type="security"; sev=tolower(t); sub(/\/sec\.?$/, "", sev) }
        else if (t ~ /^[Ss]ecurity$/) { type="security" }
        else if (t ~ /bugfix/) type="bugfix"; else if (t ~ /enhancement/) type="enhancement"
        c[type "|" sev]++ }
      END { for (k in c) { split(k, a, "|"); printf "cabi_linux_update_advisories{type=\"%s\",severity=\"%s\"} %d\n", a[1], a[2], c[k] } }'
    # oldest Critical/Important security advisory still not installed (for the 14-day Cyber Essentials rule)
    oldest=$(timeout 600 "$PM" -q updateinfo info --security 2>/dev/null | awk '
      function flush() { d = (iss != "" ? iss : upd); if (sev ~ /^(Critical|Important)/ && d != "") print d; sev=""; iss=""; upd="" }
      /^[ ]*Update ID[ ]*:/ { flush() }
      /^[ ]*Severity[ ]*:/ { sub(/^[^:]*:[ ]*/, ""); sev=$0 }
      /^[ ]*Issued[ ]*:/   { sub(/^[^:]*:[ ]*/, ""); iss=$1 }
      /^[ ]*Updated[ ]*:/  { sub(/^[^:]*:[ ]*/, ""); upd=$1 }
      END { flush() }' | sort | head -1)
    if [ -n "$oldest" ] && ts=$(date -d "$oldest" +%s 2>/dev/null); then
      echo "cabi_linux_security_update_oldest_issued_timestamp $ts"
    fi
  else
    echo "cabi_linux_updates_check_ok 0"
  fi
  # reboot needed: needs-restarting -r (exit 1 = reboot needed); otherwise compare running vs newest installed kernel
  running=$(uname -r); newest=$(rpm -q --last kernel kernel-core 2>/dev/null | head -1 | awk '{print $1}' | sed -E 's/^kernel(-core)?-//')
  kp=0; [ -n "$newest" ] && [ "$newest" != "$running" ] && kp=1
  echo "cabi_linux_kernel_update_pending $kp"
  if command -v needs-restarting >/dev/null; then
    needs-restarting -r >/dev/null 2>&1; [ $? = 1 ] && echo "cabi_linux_reboot_required 1" || echo "cabi_linux_reboot_required 0"
  else
    echo "cabi_linux_reboot_required $kp"
  fi
  echo "cabi_linux_last_package_install_timestamp $(rpm -qa --qf '%{INSTALLTIME}\n' | sort -n | tail -1)"
  echo "cabi_linux_updates_check_timestamp $(date +%s)"
} > "$TMP"
chmod 0644 "$TMP"; mv -f "$TMP" "$OUT"
SCRIPT
chmod 0755 /usr/local/sbin/cabi-linux-updates.sh
cat > /etc/systemd/system/cabi-linux-updates.service <<'UNIT'
[Unit]
Description=CABI pending-update check for Grafana (read-only)
[Service]
Type=oneshot
Nice=10
ExecStart=/usr/local/sbin/cabi-linux-updates.sh
UNIT
cat > /etc/systemd/system/cabi-linux-updates.timer <<'UNIT'
[Unit]
Description=Run the CABI pending-update check every 6 hours
[Timer]
OnBootSec=10min
OnUnitActiveSec=6h
RandomizedDelaySec=20min
Persistent=true
[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now cabi-linux-updates.timer >/dev/null
echo "Running the update check once now (can take a minute or two) ..."
systemctl start cabi-linux-updates.service || echo "WARNING: update check failed - see: journalctl -u cabi-linux-updates"
grep -E '^cabi_linux_(updates_check_ok|updates_pending_packages|reboot_required|update_advisories)' /var/lib/node_exporter/textfile/cabi_updates.prom 2>/dev/null | sed 's/^/  /'
command -v needs-restarting >/dev/null || echo "  note: needs-restarting not found (dnf-utils / yum-utils) - reboot check uses the kernel version only"

sleep 2
if curl -fs "http://localhost:${PORT}/metrics" | grep -q '^node_systemd_unit_state{name="MarkLogic.service",state="active"'; then
  echo "OK: node_exporter $VER running on $(hostname -s):${PORT}; $(curl -fs http://localhost:${PORT}/metrics | grep '^node_systemd_unit_state{name="MarkLogic.service",state="active"')"
else
  echo "node_exporter status: $(systemctl is-active node_exporter). MarkLogic.service not seen as active - check: systemctl status MarkLogic"
fi

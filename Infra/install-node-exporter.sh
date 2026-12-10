#!/usr/bin/env bash
# Installs Prometheus node_exporter on a Linux server (RHEL/Rocky/Alma or Ubuntu/Debian) for CABI Grafana.
#   - its own locked-down user 'node_exporter', TCP 9100, only the Kubernetes nodes may connect (10.10.4.0/24)
#   - opens the port in firewalld or ufw if either is running
# Run as root on the server, with the tarball next to this script (or internet access to GitHub):
#   sudo bash install-node-exporter.sh
# Re-running is safe (upgrades the binary, rewrites the unit, keeps the firewall rule).
set -euo pipefail
VER="${NODE_EXPORTER_VERSION:-1.9.1}"
ALLOW_FROM="${ALLOW_FROM:-10.10.4.0/24}"
PORT=9100
TGZ="node_exporter-${VER}.linux-amd64.tar.gz"
URL="https://github.com/prometheus/node_exporter/releases/download/v${VER}"
HERE="$(cd "$(dirname "$0")" && pwd)"
[ "$(id -u)" = 0 ] || { echo "Run as root (sudo)"; exit 1; }

T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
if [ -f "$HERE/$TGZ" ]; then cp "$HERE/$TGZ" "$T/"; echo "Using local $TGZ"
else
  echo "Downloading node_exporter $VER ..."
  curl -fsSL -o "$T/$TGZ" "$URL/$TGZ"
  curl -fsSL -o "$T/sha256sums.txt" "$URL/sha256sums.txt"
  (cd "$T" && grep " $TGZ\$" sha256sums.txt | sha256sum -c -) || { echo "Checksum FAILED - not installing"; exit 1; }
fi
tar -xzf "$T/$TGZ" -C "$T"

NOLOGIN=$(command -v nologin || echo /usr/sbin/nologin)
id node_exporter >/dev/null 2>&1 || useradd --system --no-create-home --shell "$NOLOGIN" node_exporter
systemctl stop node_exporter 2>/dev/null || true
install -m 0755 -o root -g root "$T/node_exporter-${VER}.linux-amd64/node_exporter" /usr/local/bin/node_exporter
command -v restorecon >/dev/null && restorecon /usr/local/bin/node_exporter || true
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
  --collector.systemd.unit-include=(node_exporter|sshd|ssh|chronyd|ntpd|crond|cron|httpd|nginx|apache2|postgresql.*|redis.*|solr|jetty.*|tomcat.*|docker|supervisord?|ckan.*)[.]service \\
  --collector.textfile.directory=/var/lib/node_exporter/textfile \\
  --collector.filesystem.mount-points-exclude=^/(dev|proc|run|sys|var/lib/containers|var/lib/docker)(\$\$|/)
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
  RULE="rule family=ipv4 source address=${ALLOW_FROM} port port=${PORT} protocol=tcp accept"
  firewall-cmd --permanent --query-rich-rule="$RULE" >/dev/null 2>&1 || firewall-cmd --permanent --add-rich-rule="$RULE" >/dev/null
  firewall-cmd --reload >/dev/null; echo "firewalld: ${ALLOW_FROM} allowed to TCP ${PORT}"
elif command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
  ufw allow from "$ALLOW_FROM" to any port "$PORT" proto tcp >/dev/null; echo "ufw: ${ALLOW_FROM} allowed to TCP ${PORT}"
else
  echo "No firewalld/ufw running - nothing to open on the server itself"
fi

sleep 2
if curl -fs "http://localhost:${PORT}/metrics" | grep -q '^node_uname_info'; then
  echo "OK: node_exporter $VER running on $(hostname -s):${PORT}"
else
  echo "PROBLEM: node_exporter is $(systemctl is-active node_exporter) - see: journalctl -u node_exporter -n 30"
fi

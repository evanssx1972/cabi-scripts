#!/usr/bin/env bash
# Sends FortiGate*/FortiSwitch* alerts to the infrastructure list (infra-email) instead of the Kubernetes list, emails
# FortiSwitchUplinkDown and FortiSwitchPsuFailed straight away (other warnings go to the morning digest), and points the
# email's "Open dashboard" button at the HQ network dashboard.  Usage:  bash route-fortigate-alerts.sh /path/to/prom-stack-email.yaml
set -euo pipefail
F=${1:?path to prom-stack-email.yaml}
grep -q 'FortiGate|FortiSwitch' "$F" && { echo "Already done"; exit 0; }
cp "$F" "$F.bak-$(date +%Y%m%d-%H%M)"
sed -i \
 -e 's/(VMware|Wug|UptimeRobot|Veeam|Windows)\.\*/(VMware|Wug|UptimeRobot|Veeam|Windows|FortiGate|FortiSwitch).*/' \
 -e 's/|VMwareHostNotConnected"/|VMwareHostNotConnected|FortiSwitchUplinkDown|FortiSwitchPsuFailed"/' \
 -e 's#{{ else if match "^Wug" $a }}https#{{ else if match "^Forti(Gate|Switch)" $a }}https://internal-grafana.cabi.org/d/cabi-network-hq{{ else if match "^Wug" $a }}https#' \
 -e 's#{{ else if match "^Wug" $a }}WhatsUp Gold#{{ else if match "^Forti(Gate|Switch)" $a }}HQ network{{ else if match "^Wug" $a }}WhatsUp Gold#' \
 "$F"
echo "Changed lines: $(grep -c 'Forti\(Gate\|Switch\)' "$F") (expect 4). Backup kept. Now re-apply prom-stack with your usual helm upgrade command."

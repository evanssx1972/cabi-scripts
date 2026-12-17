#!/usr/bin/env bash
# Clears NodeDiskWillFillIn7Days on a Kubernetes worker: shows what is using / and frees the safe things.
# Copy to the node and run there (sudo will prompt for the password on its own line):
#   scp node-disk-cleanup.sh its@kubernetes-node-12:~/ && ssh -t its@kubernetes-node-12 'bash ~/node-disk-cleanup.sh'
#   ./node-disk-cleanup.sh            READ-ONLY report
#   ./node-disk-cleanup.sh --apply    remove unused container images, trim the journal to 7 days / 500 MB, old rotated logs (>14 days)
# Impact: none on running pods - only images no container is using are removed (they are pulled again if needed).
set -uo pipefail
sudo -v || exit 1
echo "== / now"; df -h / | tail -1
echo; echo "== biggest folders on / (top 12, this filesystem only)"
sudo du -xh --max-depth=3 / 2>/dev/null | sort -rh | head -12
echo; echo "== journal";  sudo journalctl --disk-usage
echo; echo "== container images not used by any container"
sudo crictl images -q 2>/dev/null | wc -l | xargs echo "  images on node:"
sudo crictl ps -a -q 2>/dev/null | wc -l | xargs echo "  containers on node:"
echo; echo "== rotated logs older than 14 days in /var/log"; sudo find /var/log -type f \( -name '*.gz' -o -name '*.[0-9]' \) -mtime +14 -printf '%s\n' 2>/dev/null | awk '{s+=$1} END {printf "  %.0f MB\n", s/1048576}'
[ "${1:-}" = --apply ] || { echo; echo "Read-only. Run with --apply to free space."; exit 0; }
echo; echo "== cleaning"
sudo crictl rmi --prune 2>&1 | tail -3
sudo journalctl --vacuum-time=7d --vacuum-size=500M 2>&1 | tail -1
sudo find /var/log -type f \( -name '*.gz' -o -name '*.[0-9]' \) -mtime +14 -delete
echo; echo "== / after"; df -h / | tail -1

#!/usr/bin/env bash
# READ-ONLY: why is a node_exporter target down (LinuxExporterDown / TargetDown)? Run on kubernetes-master-01 as its.
#   ./check-exporter-target.sh 172.20.0.23
# Shows: which scrape job/config lists it, its last scrape error, ping, port 9100, reverse DNS. Changes nothing.
set -uo pipefail
IP=${1:?usage: $0 <ip>}
set -a; source ~/.config/cabi/grafana.env; set +a
P="$GRAFANA_URL/api/datasources/proxy/uid/PBFA97CFB590B2093/api/v1"
echo "== Prometheus target(s) for $IP"
curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" "$P/targets?state=active" | jq -r --arg ip "$IP" \
  '.data.activeTargets[] | select(.labels.instance|test($ip)) | "job=\(.labels.job)  instance=\(.labels.instance)  health=\(.health)\n  last scrape: \(.lastScrape)\n  error: \(.lastError)\n  labels: \(.labels|tostring)"'
echo; echo "== last time it was up"
curl -s -H "Authorization: Bearer $GRAFANA_TOKEN" --data-urlencode "query=time() - max(timestamp(up{instance=~\"$IP.*\"} == 1)) or vector(-1)" "$P/query" \
  | jq -r '.data.result[0].value[1] // "-1" | tonumber | if . < 0 then "  not up in the last 5 minutes (check the Grafana Explore graph of up{instance=~\"'"$IP"'.*\"} over 30 days)" else "  \(./60|floor) minutes ago" end'
echo; echo "== where it is configured (secrets/configmaps in monitoring)"
kubectl -n monitoring get secrets,configmaps -o json | jq -r --arg ip "$IP" '.items[] | select((.data // {}) | tostring | (contains($ip) or (@base64d? // "" | contains($ip)))) | "  \(.kind)/\(.metadata.name)"' 2>/dev/null
kubectl get scrapeconfigs,probes,servicemonitors -A -o json 2>/dev/null | jq -r --arg ip "$IP" '.items[] | select(tostring|contains($ip)) | "  \(.kind) \(.metadata.namespace)/\(.metadata.name)"'
grep -rl "$IP" ~/infra ~/hubs ~/scripts 2>/dev/null | sed 's/^/  file: /'
echo; echo "== reachability from the master"
echo -n "  DNS:  "; getent hosts "$IP" || echo "no reverse name"
echo -n "  ping: "; ping -c2 -W2 "$IP" >/dev/null 2>&1 && echo "replies" || echo "NO reply"
echo -n "  9100: "; timeout 4 bash -c "</dev/tcp/$IP/9100" 2>/dev/null && echo "open" || echo "closed / filtered"
echo -n "  22:   "; timeout 4 bash -c "</dev/tcp/$IP/22" 2>/dev/null && echo "open" || echo "closed / filtered"
cat <<'TXT'

How to read it:
  ping NO reply + 22 closed  -> server is off or gone. If decommissioned, remove it from the file/config listed above.
  ping replies + 9100 closed -> server up, node_exporter stopped or firewalled: ssh in, sudo systemctl status node_exporter
  9100 open but target down  -> scrape error above (TLS/timeout) - paste it to me.
TXT

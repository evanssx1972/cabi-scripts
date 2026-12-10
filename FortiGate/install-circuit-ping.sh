#!/usr/bin/env bash
# Finds the blackbox exporter, checks it has an "icmp" module, and applies circuit-ping-probe.yaml.
set -euo pipefail
cd "$(dirname "$0")"
read -r NS SVC PORT < <(kubectl get svc -A -o json | jq -r '.items[] | select(.metadata.name|test("blackbox")) | "\(.metadata.namespace) \(.metadata.name) \(.spec.ports[0].port)"' | head -1)
[ -n "${SVC:-}" ] || { echo "No blackbox exporter service found"; exit 1; }
ADDR="$SVC.$NS.svc:$PORT"; echo "blackbox exporter: $ADDR"
CFG=$(kubectl -n "$NS" get configmap -o json | jq -r '.items[] | select(.metadata.name|test("blackbox")) | .data[]' 2>/dev/null || true)
if ! grep -qE '^\s+icmp:' <<<"$CFG"; then
  echo "!! The blackbox exporter has no 'icmp' module yet. Add this under modules: in its config, then re-run:"
  echo "     icmp:"
  echo "       prober: icmp"
  echo "       timeout: 5s"
  echo "       icmp: {preferred_ip_protocol: ip4}"
  echo "   (the pod also needs capability NET_RAW - the helm chart's default securityContext allows it)"
  exit 1
fi
sed "s|BLACKBOX_ADDRESS|$ADDR|" circuit-ping-probe.yaml | kubectl apply -f -
echo "Applied. Check in ~1 minute:  probe_success{job=\"circuit-ping\"}  (1 = gateway answering)"

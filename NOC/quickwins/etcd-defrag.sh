#!/usr/bin/env bash
# Clears the etcdDatabaseHighFragmentationRatio alerts: defragments each etcd member, one at a time, leader last.
#   ./etcd-defrag.sh            READ-ONLY: health, leader, DB size in use vs allocated, per member
#   ./etcd-defrag.sh --apply    snapshot first, then defrag followers, then the leader, with a health check after each
# Run on kubernetes-master-01 as its (uses kubectl exec into the etcd static pods - no sudo needed).
# Impact: each member pauses for a few seconds while it defrags; the other two keep the cluster running. Out of hours is best.
# Rollback: not needed (defrag only compacts the file). The snapshot is for disaster recovery only.
set -euo pipefail
NS=kube-system
E='ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key'
PODS=$(kubectl -n $NS get pods -l component=etcd -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
[ -n "$PODS" ] || { echo "No etcd pods found (label component=etcd in kube-system)"; exit 1; }
status() {
  printf '%-28s %-8s %-10s %-12s %-12s %s\n' POD HEALTH LEADER DB_ALLOC DB_IN_USE IN_USE_%
  for p in $PODS; do
    j=$(kubectl -n $NS exec "$p" -- sh -c "$E endpoint status -w json" 2>/dev/null) || { echo "$p  could not read status"; continue; }
    h=$(kubectl -n $NS exec "$p" -- sh -c "$E endpoint health" >/dev/null 2>&1 && echo ok || echo FAIL)
    echo "$j" | jq -r --arg p "$p" --arg h "$h" '.[0].Status as $s | [$p, $h, (if $s.leader == $s.header.member_id then "yes" else "-" end),
      "\($s.dbSize/1048576|floor)MB", "\(($s.dbSizeInUse // 0)/1048576|floor)MB", "\(if $s.dbSize > 0 then (($s.dbSizeInUse // 0)*100/$s.dbSize|floor) else 0 end)%"] | @tsv' \
      | awk -F'\t' '{printf "%-28s %-8s %-10s %-12s %-12s %s\n",$1,$2,$3,$4,$5,$6}'
  done
}
echo "== etcd now"; status
[ "${1:-}" = --apply ] || { echo; echo "Read-only. Under 50% in use = fragmented. Run with --apply to defragment (followers first, leader last)."; exit 0; }

FIRST=$(echo "$PODS" | head -1); TS=$(date +%Y%m%d-%H%M)
echo; echo "== snapshot (kept on the node, /var/lib/etcd/predefrag-$TS.db)"
kubectl -n $NS exec "$FIRST" -- sh -c "$E snapshot save /var/lib/etcd/predefrag-$TS.db" | tail -1
LEADER=""
for p in $PODS; do
  j=$(kubectl -n $NS exec "$p" -- sh -c "$E endpoint status -w json")
  [ "$(echo "$j" | jq -r '.[0].Status | (.leader == .header.member_id)')" = true ] && LEADER=$p
done
for p in $(echo "$PODS" | grep -v "^$LEADER$") $LEADER; do
  echo; echo "== defrag $p $([ "$p" = "$LEADER" ] && echo '(leader)')"
  kubectl -n $NS exec "$p" -- sh -c "$E defrag --command-timeout=60s"
  sleep 5
  kubectl -n $NS exec "$p" -- sh -c "$E endpoint health" || { echo "STOP: $p is not healthy after defrag - not touching the others. Check: kubectl -n $NS logs $p"; exit 1; }
done
echo; echo "== etcd after"; status
echo "Done. The alerts clear within about 10 minutes. Remove the snapshot later with: kubectl -n $NS exec $FIRST -- rm /var/lib/etcd/predefrag-$TS.db"

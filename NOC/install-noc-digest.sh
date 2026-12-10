#!/usr/bin/env bash
# Installs / updates the NOC morning digest on the on-prem cluster, then sends a test copy to TEST_TO.
#   ./install-noc-digest.sh
#   TEST_TO=you@cabi.org ./install-noc-digest.sh
# Recipients: DIGEST_TO in noc-digest.sh (default s.evans, s.steele, m.sharma) - or override on the CronJob:
#   kubectl -n monitoring set env cronjob/noc-digest DIGEST_TO="a@cabi.org,b@cabi.org"
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring; TEST_TO=${TEST_TO:-s.evans@cabi.org}
sed -i 's/\r$//' noc-digest.sh
kubectl -n $NS create configmap noc-digest-script --from-file=noc-digest.sh --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f noc-digest-cronjob.yaml
J=noc-digest-test-$(date +%H%M%S)
kubectl -n $NS create job $J --from=cronjob/noc-digest --dry-run=client -o yaml \
  | sed "s|^\(\s*\)env:|\1env:\n\1- name: DIGEST_TO\n\1  value: \"$TEST_TO\"|" | kubectl apply -f -
echo "Waiting for $J ..."
for i in $(seq 1 60); do S=$(kubectl -n $NS get job $J -o jsonpath='{.status.succeeded}{.status.failed}'); [ -n "$S" ] && break; sleep 5; done
kubectl -n $NS logs job/$J --tail=20 || true
kubectl -n $NS get cronjob noc-digest

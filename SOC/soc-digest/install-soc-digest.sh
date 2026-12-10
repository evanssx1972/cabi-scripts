#!/usr/bin/env bash
# Installs / updates the SOC morning digest on the on-prem cluster.
#   ./install-soc-digest.sh                     install or update, then send a test copy to TEST_TO
#   TEST_TO=you@cabi.org ./install-soc-digest.sh
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring; TEST_TO=${TEST_TO:-s.evans@cabi.org}
kubectl -n $NS create configmap soc-digest-script --from-file=soc-digest.sh --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f soc-digest-cronjob.yaml
# security alerts now go in the SOC digest, so drop the old "Security" list from the 08:05 alert digest
kubectl -n $NS set env cronjob/alert-digest DIGEST_LISTS="email-digest,email|Kubernetes / applications|s.evans@cabi.org,s.steele@cabi.org,p.barton@cabi.org
infra-digest,infra-email|Infrastructure|s.evans@cabi.org,s.steele@cabi.org,m.sharma@cabi.org"
# test run: same pod spec as the CronJob, sent to TEST_TO only
J=soc-digest-test-$(date +%H%M%S)
kubectl -n $NS create job $J --from=cronjob/soc-digest --dry-run=client -o yaml \
  | sed "s|^\(\s*\)env:|\1env:\n\1- name: DIGEST_TO\n\1  value: \"$TEST_TO\"|" | kubectl apply -f -
echo "Waiting for $J ..."
for i in $(seq 1 60); do
  S=$(kubectl -n $NS get job $J -o jsonpath='{.status.succeeded}{.status.failed}')
  [ -n "$S" ] && break; sleep 5
done
kubectl -n $NS logs job/$J --tail=20 || true
kubectl -n $NS get cronjob soc-digest

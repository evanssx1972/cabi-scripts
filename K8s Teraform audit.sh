#!/usr/bin/env bash
# Read-only audit of a Kubernetes cluster, to scope a Terraform import.
# Makes NO changes. Never reads secret contents (names and types only).
#
# Usage:  ./k8s-audit.sh [kube-context]
#         (defaults to your current kubectl context)
# Output: ./k8s-audit-<context>-<timestamp>/
#           summary.txt   <- paste this back for review
#           yaml/         <- exported definitions, useful later for imports

set -uo pipefail

CTX="${1:-$(kubectl config current-context)}"
K="kubectl --context=$CTX"
OUT="k8s-audit-${CTX//[^a-zA-Z0-9_-]/_}-$(date +%Y%m%d-%H%M)"
mkdir -p "$OUT/yaml"
SUMMARY="$OUT/summary.txt"
SYSTEM_NS='^(kube-system|kube-public|kube-node-lease)$'

section() { printf '\n===== %s =====\n' "$1" | tee -a "$SUMMARY"; }
run()     { "$@" 2>&1 | tee -a "$SUMMARY"; }

echo "Auditing context: $CTX" | tee "$SUMMARY"
echo "Run at: $(date -Is)" | tee -a "$SUMMARY"

section "1. Cluster and version"
run $K version
run $K cluster-info

section "2. Nodes"
run $K get nodes -o wide

section "3. Distribution hints"
$K get cm -n kube-system kubeadm-config >/dev/null 2>&1 \
  && echo "kubeadm-config ConfigMap found -> likely kubeadm" | tee -a "$SUMMARY"
$K get nodes -o jsonpath='{.items[0].status.nodeInfo.kubeletVersion}' 2>/dev/null \
  | grep -qiE 'rke2|k3s' && echo "RKE2/k3s kubelet version detected" | tee -a "$SUMMARY"
echo "Namespaces hinting at platform / add-ons:" | tee -a "$SUMMARY"
$K get ns -o name | sed 's#namespace/##' \
  | grep -E 'cattle|rancher|vmware|tanzu|tkg|calico|tigera|cilium|flannel|metallb|ingress|cert-manager|longhorn|argocd|flux|monitoring|prometheus' \
  | tee -a "$SUMMARY" || echo "  (none matched)" | tee -a "$SUMMARY"

section "4. Namespaces"
run $K get ns --show-labels

section "5. Per-namespace inventory (non-system)"
KINDS="deploy,sts,ds,cronjob,svc,ing,cm,secret,pvc,sa,role,rolebinding,networkpolicy,resourcequota,limitrange"
for ns in $($K get ns -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | grep -vE "$SYSTEM_NS"); do
  echo "--- $ns ---" | tee -a "$SUMMARY"
  for kind in ${KINDS//,/ }; do
    n=$($K get "$kind" -n "$ns" --no-headers 2>/dev/null | wc -l)
    [ "$n" -gt 0 ] && printf '  %-15s %s\n' "$kind" "$n" | tee -a "$SUMMARY"
  done
  # Export the things Terraform would most likely manage (no secrets)
  $K get role,rolebinding,networkpolicy,resourcequota,limitrange,sa -n "$ns" -o yaml \
    > "$OUT/yaml/$ns-policy.yaml" 2>/dev/null
done

section "6. How workloads were deployed (Helm label = Helm; blank = likely kubectl/manual)"
printf 'KIND\tNAMESPACE\tNAME\tMANAGED-BY\tHELM-RELEASE\n' | tee -a "$SUMMARY"
$K get deploy,sts,ds,svc,ing -A -o jsonpath='{range .items[*]}{.kind}{"\t"}{.metadata.namespace}{"\t"}{.metadata.name}{"\t"}{.metadata.labels.app\.kubernetes\.io/managed-by}{"\t"}{.metadata.annotations.meta\.helm\.sh/release-name}{"\n"}{end}' \
  | grep -vE "	(kube-system|kube-public|kube-node-lease)	" | tee -a "$SUMMARY"

section "7. Helm releases"
if command -v helm >/dev/null; then
  run helm --kube-context "$CTX" list -A
else
  echo "helm not installed on this machine - skipped" | tee -a "$SUMMARY"
fi

section "8. Exposed services (NodePort / LoadBalancer)"
$K get svc -A --no-headers 2>/dev/null | awk '$3=="NodePort" || $3=="LoadBalancer"' | tee -a "$SUMMARY"

section "9. Cluster-scoped resources"
run $K get storageclass
run $K get ingressclass
run $K get pv
echo "Non-system ClusterRoles:" | tee -a "$SUMMARY"
$K get clusterrole -o name | grep -v 'system:' | tee -a "$SUMMARY"
echo "Non-system ClusterRoleBindings:" | tee -a "$SUMMARY"
$K get clusterrolebinding -o name | grep -v 'system:' | tee -a "$SUMMARY"
$K get clusterrole,clusterrolebinding,storageclass,ingressclass -o yaml > "$OUT/yaml/cluster-scoped.yaml" 2>/dev/null

section "10. CRDs (by API group)"
$K get crd -o jsonpath='{range .items[*]}{.spec.group}{"\n"}{end}' | sort | uniq -c | tee -a "$SUMMARY"

section "11. Secrets (names and types only - no contents)"
$K get secret -A -o custom-columns=NAMESPACE:.metadata.namespace,NAME:.metadata.name,TYPE:.type 2>/dev/null \
  | grep -vE "^(kube-system|kube-public|kube-node-lease) " | grep -v 'helm.sh/release' | tee -a "$SUMMARY"

section "12. Container images in use"
$K get pods -A -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' \
  | sort | uniq -c | sort -rn | tee -a "$SUMMARY"

echo
echo "Done. Review $SUMMARY before sharing (it contains internal names, hostnames and image paths)."
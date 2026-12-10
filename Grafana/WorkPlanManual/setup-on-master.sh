#!/usr/bin/env bash
# One-off setup of the IT Operations work plan dashboard (manual-refresh version).
# Run on kubernetes-master-01 from a folder holding: setup-on-master.sh, workplan-files.yaml, workplan-dashboard.json
#   ./setup-on-master.sh            install/update: CSV web server, Grafana data source + dashboard, publish-only key
#   ./setup-on-master.sh --key      only make a new publish-only key (e.g. a new PC, or after --revoke-key)
#   ./setup-on-master.sh --revoke-key   invalidate the current publish-only key
#   ./setup-on-master.sh --remove   take everything out again
# The publish-only key (~/workplan-publisher.yaml) lets Publish-WorkPlan.ps1 on a PC update ConfigMap
# monitoring/workplan-data and nothing else. Copy it to the PC, then delete it here.
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring
KEYOUT="$HOME/workplan-publisher.yaml"
for f in workplan-files.yaml workplan-dashboard.json; do [ -s "$f" ] || { echo "missing ./$f - copy it next to this script"; exit 1; }; done
command -v jq >/dev/null || { echo "needs jq (sudo apt install jq)"; exit 1; }

make_key() {
  echo "== Publish-only key (ServiceAccount workplan-publisher: get/patch ConfigMap workplan-data only)"
  kubectl apply -f - <<EOF
apiVersion: v1
kind: ServiceAccount
metadata: {name: workplan-publisher, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: workplan-publisher, namespace: $NS}
rules:
- apiGroups: [""]
  resources: [configmaps]
  resourceNames: [workplan-data]
  verbs: [get, patch, update]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: workplan-publisher, namespace: $NS}
subjects: [{kind: ServiceAccount, name: workplan-publisher, namespace: $NS}]
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: workplan-publisher}
---
apiVersion: v1
kind: Secret
metadata:
  name: workplan-publisher-token
  namespace: $NS
  annotations: {kubernetes.io/service-account.name: workplan-publisher}
type: kubernetes.io/service-account-token
EOF
  for i in $(seq 1 20); do
    TOKEN=$(kubectl -n $NS get secret workplan-publisher-token -o jsonpath='{.data.token}' 2>/dev/null | base64 -d || true)
    [ -n "$TOKEN" ] && break; sleep 1
  done
  [ -n "$TOKEN" ] || { echo "token was not issued - check: kubectl -n $NS describe secret workplan-publisher-token"; exit 1; }
  CA=$(kubectl -n $NS get secret workplan-publisher-token -o jsonpath='{.data.ca\.crt}')
  SERVER=${API_SERVER:-$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')}
  case "$SERVER" in
    *127.0.0.1*|*localhost*)
      echo "  WARNING: this kubeconfig uses $SERVER, which a PC can't reach."
      echo "           Re-run with the address PCs use, e.g.: API_SERVER=https://<master IP or name>:6443 $0 --key"; exit 1;;
  esac
  ( umask 077; cat > "$KEYOUT" <<EOF
apiVersion: v1
kind: Config
clusters:
- name: onprem
  cluster:
    server: $SERVER
    certificate-authority-data: $CA
users:
- name: workplan-publisher
  user:
    token: $TOKEN
contexts:
- name: workplan-publisher
  context: {cluster: onprem, user: workplan-publisher, namespace: $NS}
current-context: workplan-publisher
EOF
  )
  echo "  checking the key works and can do nothing else:"
  echo "    update workplan-data: $(kubectl --kubeconfig "$KEYOUT" -n $NS auth can-i patch configmap/workplan-data)"
  echo "    delete pods:          $(kubectl --kubeconfig "$KEYOUT" -n $NS auth can-i delete pods || true)"
  echo "    read secrets:         $(kubectl --kubeconfig "$KEYOUT" -n $NS auth can-i get secrets || true)"
  echo
  echo "  Key written to $KEYOUT (API server $SERVER)."
  echo "  On your PC (VPN on), copy it and then delete it here:"
  echo "    scp $(whoami)@$(hostname -f):$KEYOUT \$HOME\\.kube\\workplan-publisher.yaml"
  echo "    rm $KEYOUT        <- on this server, after copying"
}

case "${1:-}" in
  --remove)
    for o in deployment/workplan-files service/workplan-files networkpolicy/workplan-files configmap/workplan-data \
             configmap/workplan-grafana-datasource configmap/workplan-grafana-dashboard \
             rolebinding/workplan-publisher role/workplan-publisher secret/workplan-publisher-token serviceaccount/workplan-publisher; do
      kubectl -n $NS delete "$o" --ignore-not-found
    done; echo "Removed."; exit 0;;
  --revoke-key)
    kubectl -n $NS delete secret workplan-publisher-token --ignore-not-found
    echo "Key revoked (any copy of workplan-publisher.yaml stops working). Make a new one with: $0 --key"; exit 0;;
  --key) make_key; exit 0;;
esac

echo "== Grafana"
GPOD=$(kubectl -n $NS get pod -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
[ -n "$GPOD" ] || { echo "no Grafana pod (label app.kubernetes.io/name=grafana) in $NS"; exit 1; }
echo "  pod $GPOD ($(kubectl -n $NS get pod "$GPOD" -o jsonpath='{.spec.containers[*].name}'))"
if kubectl -n $NS exec "$GPOD" -c grafana -- ls /var/lib/grafana/plugins 2>/dev/null | grep -q yesoreyeram-infinity-datasource; then
  echo "  Infinity plugin: installed"
else
  echo "  WARNING: Infinity plugin NOT installed - do step 1 of the README (Helm values), or panels show 'plugin not found'."
fi

echo "== CSV web server (workplan-files)"
kubectl apply --server-side --force-conflicts --field-manager=setup-workplan -f workplan-files.yaml
if ! kubectl -n $NS get configmap workplan-data >/dev/null 2>&1; then
  kubectl -n $NS create configmap workplan-data --from-literal=README.txt='Filled by Publish-WorkPlan.ps1'
  kubectl -n $NS label configmap workplan-data app.kubernetes.io/name=workplan-files
fi

echo "== Grafana data source + dashboard (through the Grafana API - this Grafana has no sidecars)"
# Needs a Grafana service account token with the Admin role (README, step 3). It is only used for this run.
[ -n "${GF_TOKEN:-}" ] || { read -rs -p "  Grafana service account token (Admin role): " GF_TOKEN; echo; }
GPORT=$(kubectl -n $NS get svc grafana -o jsonpath='{.spec.ports[0].port}')
kubectl -n $NS port-forward svc/grafana 13000:"$GPORT" >/dev/null 2>&1 & PF=$!
B=$(mktemp); P=$(mktemp); trap 'kill $PF 2>/dev/null; rm -f "$B" "$P"' EXIT
GURL=http://127.0.0.1:13000; CODE=000
for i in $(seq 1 15); do curl -s -o /dev/null "$GURL/api/health" && break; sleep 1; done
api() {  # api METHOD PATH [BODYFILE] -> HTTP code in $CODE, body in $B
  local m=$1 p=$2 f=${3:-}
  CODE=$(curl -s -o "$B" -w '%{http_code}' -X "$m" "$GURL$p" -H @<(printf 'Authorization: Bearer %s\n' "$GF_TOKEN") \
         -H 'Content-Type: application/json' ${f:+--data-binary @"$f"}); }
ok() { case "$CODE" in 2*) echo "  OK ($CODE) $1";; *) echo "  FAILED ($CODE): $(head -c 300 "$B")"; return 1;; esac; }

api GET /api/user; [ "$CODE" = 200 ] || { echo "  Grafana rejected the token ($CODE): $(head -c 200 "$B")"; exit 1; }
jq -n '{name: "Work plan (CSV)", uid: "cabi-workplan-csv", type: "yesoreyeram-infinity-datasource", access: "proxy",
        jsonData: {allowedHosts: ["http://workplan-files.monitoring.svc:8080"]}}' > "$P"
api GET /api/datasources/uid/cabi-workplan-csv
if [ "$CODE" = 200 ]; then api PUT /api/datasources/uid/cabi-workplan-csv "$P"; else api POST /api/datasources "$P"; fi
ok "data source 'Work plan (CSV)'" || exit 1

api GET "/api/search?type=dash-folder&query=CABI"
FUID=$(jq -r '[.[] | select(.title == "CABI")][0].uid // empty' "$B")
if [ -z "$FUID" ]; then echo '{"title":"CABI"}' > "$P"; api POST /api/folders "$P"; ok "folder CABI" || exit 1; FUID=$(jq -r .uid "$B"); fi
jq -c --arg fu "$FUID" '{dashboard: (. + {id: null}), folderUid: $fu, overwrite: true, message: "setup-on-master.sh"}' workplan-dashboard.json > "$P"
api POST /api/dashboards/db "$P"; ok "dashboard (folder CABI)" || exit 1

if [ -s "$KEYOUT" ] || kubectl -n $NS get secret workplan-publisher-token >/dev/null 2>&1; then
  echo "== Publish-only key already exists - kept (make a new one with: $0 --key)"
else
  make_key
fi
echo
echo "Done. Next: copy the key to your PC (above), then run .\\Publish-WorkPlan.ps1 on the PC."
echo "Dashboard: https://internal-grafana.cabi.org/d/cabi-workplan"

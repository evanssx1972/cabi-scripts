#!/usr/bin/env bash
# One-off setup of the Software EOL Catalogue dashboard on the ON-PREM Grafana (internal-grafana.cabi.org).
# Run on kubernetes-master-01 from a folder holding: setup-eol-on-master.sh, eol-catalogue-web.yaml, grafana-eol-dashboard.json
#   ./setup-eol-on-master.sh               install/update: web server, Infinity data source, dashboard, publish-only key
#   ./setup-eol-on-master.sh --key         only make a new publish-only key (e.g. after --revoke-key)
#   ./setup-eol-on-master.sh --revoke-key  invalidate the current key
#   ./setup-eol-on-master.sh --remove      take everything out again (leaves the dashboard; delete it in Grafana)
# The publish-only key (~/eol-publisher.yaml) lets Run-EolCatalogue.ps1 on UK-PS1 update ConfigMap
# monitoring/eol-catalogue-data and nothing else. Copy it to UK-PS1, then delete it here.
# This Grafana has no dashboard sidecar and the Infinity plugin is already installed, so do NOT apply
# k8s/grafana-values-infinity.yaml from the handover (it would replace the existing data sources).
set -euo pipefail
cd "$(dirname "$0")"
NS=monitoring
CM=eol-catalogue-data
KEYOUT="$HOME/eol-publisher.yaml"
DS_UID=cabi-eol-infinity
FOLDER="Infrastructure"
for f in eol-catalogue-web.yaml grafana-eol-dashboard.json; do [ -s "$f" ] || { echo "missing ./$f - copy it next to this script"; exit 1; }; done
command -v jq >/dev/null || { echo "needs jq (sudo apt install jq)"; exit 1; }

make_key() {
  echo "== Publish-only key (ServiceAccount eol-publisher: get/patch ConfigMap $CM only)"
  kubectl apply -f - <<EOF
apiVersion: v1
kind: ServiceAccount
metadata: {name: eol-publisher, namespace: $NS}
automountServiceAccountToken: false
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata: {name: eol-publisher, namespace: $NS}
rules:
- apiGroups: [""]
  resources: [configmaps]
  resourceNames: [$CM]
  verbs: [get, patch, update]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata: {name: eol-publisher, namespace: $NS}
subjects: [{kind: ServiceAccount, name: eol-publisher, namespace: $NS}]
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: eol-publisher}
---
apiVersion: v1
kind: Secret
metadata:
  name: eol-publisher-token
  namespace: $NS
  annotations: {kubernetes.io/service-account.name: eol-publisher}
type: kubernetes.io/service-account-token
EOF
  for i in $(seq 1 20); do
    TOKEN=$(kubectl -n $NS get secret eol-publisher-token -o jsonpath='{.data.token}' 2>/dev/null | base64 -d || true)
    [ -n "$TOKEN" ] && break; sleep 1
  done
  [ -n "$TOKEN" ] || { echo "token was not issued - check: kubectl -n $NS describe secret eol-publisher-token"; exit 1; }
  CA=$(kubectl -n $NS get secret eol-publisher-token -o jsonpath='{.data.ca\.crt}')
  SERVER=${API_SERVER:-$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')}
  case "$SERVER" in
    *127.0.0.1*|*localhost*)
      echo "  WARNING: this kubeconfig uses $SERVER, which UK-PS1 can't reach."
      echo "           Re-run with the address UK-PS1 uses, e.g.: API_SERVER=https://<master IP or name>:6443 $0 --key"; exit 1;;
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
- name: eol-publisher
  user:
    token: $TOKEN
contexts:
- name: eol-publisher
  context: {cluster: onprem, user: eol-publisher, namespace: $NS}
current-context: eol-publisher
EOF
  )
  echo "  checking the key works and can do nothing else:"
  echo "    update $CM: $(kubectl --kubeconfig "$KEYOUT" -n $NS auth can-i patch configmap/$CM)"
  echo "    update workplan-data:      $(kubectl --kubeconfig "$KEYOUT" -n $NS auth can-i patch configmap/workplan-data || true)"
  echo "    read secrets:              $(kubectl --kubeconfig "$KEYOUT" -n $NS auth can-i get secrets || true)"
  echo
  echo "  Key written to $KEYOUT (API server $SERVER)."
  echo "  Copy it to UK-PS1 as C:\\scripts\\EOL\\eol-publisher.yaml (readable only by the account that runs the task),"
  echo "  then delete it here:  rm $KEYOUT"
}

case "${1:-}" in
  --remove)
    for o in deployment/eol-catalogue service/eol-catalogue networkpolicy/eol-catalogue configmap/$CM \
             rolebinding/eol-publisher role/eol-publisher secret/eol-publisher-token serviceaccount/eol-publisher; do
      kubectl -n $NS delete "$o" --ignore-not-found
    done; echo "Removed (dashboard and data source left in Grafana)."; exit 0;;
  --revoke-key)
    kubectl -n $NS delete secret eol-publisher-token --ignore-not-found
    echo "Key revoked (any copy of eol-publisher.yaml stops working). Make a new one with: $0 --key"; exit 0;;
  --key) make_key; exit 0;;
esac

echo "== Grafana"
GPOD=$(kubectl -n $NS get pod -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
[ -n "$GPOD" ] || { echo "no Grafana pod (label app.kubernetes.io/name=grafana) in $NS"; exit 1; }
if kubectl -n $NS exec "$GPOD" -c grafana -- ls /var/lib/grafana/plugins 2>/dev/null | grep -q yesoreyeram-infinity-datasource; then
  echo "  Infinity plugin: installed"
else
  echo "  WARNING: Infinity plugin not found in $GPOD - panels will show 'plugin not found'."
fi
if kubectl -n $NS exec "$GPOD" -c grafana -- wget -q -T 10 -O /dev/null https://endoflife.date/api/ubuntu.json 2>/dev/null; then
  echo "  endoflife.date reachable from Grafana: yes (live lookup panels will work)"
else
  echo "  endoflife.date reachable from Grafana: NO - the catalogue still works; the live lookup panels will be empty"
  echo "  until the firewall/proxy allows https://endoflife.date from the cluster."
fi

echo "== Catalogue web server (eol-catalogue)"
if ! kubectl -n $NS get configmap $CM >/dev/null 2>&1; then
  kubectl -n $NS create configmap $CM --from-literal=eol-catalogue.json='{"summary":{},"items":[],"byYear":[],"unmapped":[]}'
  kubectl -n $NS label configmap $CM app.kubernetes.io/name=eol-catalogue
fi
kubectl apply --server-side --force-conflicts --field-manager=setup-eol -f eol-catalogue-web.yaml
kubectl -n $NS rollout status deployment/eol-catalogue --timeout=120s

echo "== Grafana data source + dashboard (through the Grafana API - this Grafana has no sidecars)"
[ -n "${GF_TOKEN:-}" ] || { read -rs -p "  Grafana service account token (Admin role): " GF_TOKEN; echo; }
GPORT=$(kubectl -n $NS get svc grafana -o jsonpath='{.spec.ports[0].port}')
kubectl -n $NS port-forward svc/grafana 13001:"$GPORT" >/dev/null 2>&1 & PF=$!
B=$(mktemp); P=$(mktemp); trap 'kill $PF 2>/dev/null; rm -f "$B" "$P"' EXIT
GURL=http://127.0.0.1:13001; CODE=000
for i in $(seq 1 15); do curl -s -o /dev/null "$GURL/api/health" && break; sleep 1; done
api() {
  local m=$1 p=$2 f=${3:-}
  CODE=$(curl -s -o "$B" -w '%{http_code}' -X "$m" "$GURL$p" -H @<(printf 'Authorization: Bearer %s\n' "$GF_TOKEN") \
         -H 'Content-Type: application/json' ${f:+--data-binary @"$f"}); }
ok() { case "$CODE" in 2*) echo "  OK ($CODE) $1";; *) echo "  FAILED ($CODE): $(head -c 300 "$B")"; return 1;; esac; }

api GET /api/user; [ "$CODE" = 200 ] || { echo "  Grafana rejected the token ($CODE): $(head -c 200 "$B")"; exit 1; }
jq -n --arg uid "$DS_UID" '{name: "EOL catalogue (Infinity)", uid: $uid, type: "yesoreyeram-infinity-datasource", access: "proxy",
      jsonData: {allowedHosts: ["http://eol-catalogue.monitoring.svc.cluster.local", "https://endoflife.date"]}}' > "$P"
api GET /api/datasources/uid/$DS_UID
if [ "$CODE" = 200 ]; then api PUT /api/datasources/uid/$DS_UID "$P"; else api POST /api/datasources "$P"; fi
ok "data source 'EOL catalogue (Infinity)'" || exit 1

api GET "/api/search?type=dash-folder&query=$FOLDER"
FUID=$(jq -r --arg t "$FOLDER" '[.[] | select(.title == $t)][0].uid // empty' "$B")
if [ -z "$FUID" ]; then jq -n --arg t "$FOLDER" '{title: $t}' > "$P"; api POST /api/folders "$P"; ok "folder $FOLDER" || exit 1; FUID=$(jq -r .uid "$B"); fi
# Point the dashboard's data source variable at the EOL data source (the Work plan Infinity source would be blocked
# by its allowed-hosts list), then import.
jq -c --arg fu "$FUID" --arg ds "$DS_UID" '
  .templating.list |= map(if .name == "ds" then . + {regex: "/EOL catalogue/", current: {text: "EOL catalogue (Infinity)", value: $ds}} else . end)
  | {dashboard: (. + {id: null}), folderUid: $fu, overwrite: true, message: "setup-eol-on-master.sh"}' grafana-eol-dashboard.json > "$P"
api POST /api/dashboards/db "$P"; ok "dashboard (folder $FOLDER)" || exit 1

if kubectl -n $NS get secret eol-publisher-token >/dev/null 2>&1; then
  echo "== Publish-only key already exists - kept (make a new one with: $0 --key)"
else
  make_key
fi
echo
echo "Done. Next: copy the key to UK-PS1, update Run-EolCatalogue.ps1 there, and run it."
echo "Dashboard: https://internal-grafana.cabi.org/d/cabi-software-eol"

#!/usr/bin/env bash
# Grafana 12.4 -> 13.x for the on-prem Grafana (Helm release "grafana", namespace monitoring). Run on kubernetes-master-01.
#   ./grafana13-upgrade.sh --test      throwaway copy (release grafana13-test, no storage, not exposed): imports every dashboard
#                                      from ~/grafana-inventory, checks each one opens and converts to the new format, then removes itself
#   ./grafana13-upgrade.sh --upgrade   backup (database + Helm values), upgrade the real Grafana, health check
#   ./grafana13-upgrade.sh --rollback  back to the previous Helm revision (12.4)
# Version: newest 13.x.y from Docker Hub (never 13.0.0 - it had a data-loss bug); override with TAG=13.x.y ./grafana13-upgrade.sh ...
# Needs: helm kubectl jq curl. Same chart (grafana/grafana 9.0.0) - only the image tag changes, everything else is kept (--reuse-values).
set -euo pipefail
NS=monitoring; REL=grafana; TEST=grafana13-test; MODE=${1:-}
CHART=$(helm -n $NS list -f "^$REL\$" -o json | jq -r '.[0].chart'); VER=${CHART##*-}
REPO=$(helm repo list -o json | jq -r '[.[] | select(.url | test("grafana.github.io/helm-charts|grafana-community"))][0].name')
[ -n "$REPO" ] && [ "$REPO" != null ] || { echo "No Grafana Helm repo configured"; exit 1; }
if [ -z "${TAG:-}" ]; then
  TAG=$(curl -s "https://hub.docker.com/v2/repositories/grafana/grafana/tags?page_size=100&name=13." \
        | jq -r '.results[].name' | grep -E '^13\.[0-9]+\.[0-9]+$' | grep -v '^13\.0\.0$' | sort -V | tail -1)
fi
[ -n "$TAG" ] || { echo "Could not find a Grafana 13 image tag on Docker Hub - set TAG=13.x.y"; exit 1; }
CUR=$(kubectl -n $NS get deploy $REL -o jsonpath='{.spec.template.spec.containers[?(@.name=="grafana")].image}')
echo "Chart $CHART ($REPO) | running: $CUR | target: grafana/grafana:$TAG"

case "$MODE" in
--test)
  D=~/grafana-inventory; ls $D/dash-*.json >/dev/null 2>&1 || { echo "Run the inventory export first (~/grafana-inventory)"; exit 1; }
  PW=$(openssl rand -hex 12)
  helm -n $NS get values $REL -o json | jq --arg pw "$PW" --arg tag "$TAG" '
      {plugins: (.plugins // []), "grafana.ini": {feature_toggles: (."grafana.ini".feature_toggles // {})},
       image: {tag: $tag}, adminPassword: $pw, persistence: {enabled: false}, ingress: {enabled: false},
       sidecar: {dashboards: {enabled: false}, datasources: {enabled: false}}}' > /tmp/g13-test.json
  helm upgrade --install $TEST "$REPO/grafana" -n $NS --version "$VER" -f /tmp/g13-test.json >/dev/null
  kubectl -n $NS rollout status deploy/$TEST --timeout=300s
  kubectl -n $NS port-forward svc/$TEST 3013:80 >/dev/null 2>&1 & PF=$!; trap 'kill $PF 2>/dev/null; rm -f /tmp/g13-test.json' EXIT; sleep 5
  A=(-s -u "admin:$PW" -H 'Content-Type: application/json'); G=http://127.0.0.1:3013
  echo "Test Grafana: $(curl "${A[@]}" $G/api/health | jq -r .version)  plugins: $(curl "${A[@]}" "$G/api/plugins?type=panel" | jq -r '[.[].id] | map(select(test("polystat|dynamictext|echarts|flow"))) | join(", ")')"
  ok=0; bad=0
  for f in $D/dash-*.json; do
    u=$(jq -r .dashboard.uid "$f"); t=$(jq -r .dashboard.title "$f")
    r=$(jq '{dashboard: (.dashboard | del(.id)), overwrite: true}' "$f" | curl "${A[@]}" -X POST $G/api/dashboards/db -d @- | jq -r '.status // .message')
    c=$(curl "${A[@]}" "$G/apis/dashboard.grafana.app/v2beta1/namespaces/default/dashboards/$u" | jq -r 'if .status.conversion.failed then "CONVERSION FAILED: " + (.status.conversion.error // "") elif .spec then "ok" else (.message // "error") end')
    if [ "$r" = success ] && [ "$c" = ok ]; then ok=$((ok+1)); else bad=$((bad+1)); printf '  PROBLEM %-24s %-45s import=%s v2=%s\n' "$u" "${t:0:45}" "$r" "$c"; fi
  done
  echo "Dashboards OK on $TAG: $ok, with problems: $bad"
  helm -n $NS uninstall $TEST >/dev/null && echo "Test copy removed."
  ;;
--upgrade)
  B=~/grafana-backup-$(date +%Y%m%d-%H%M); mkdir -p "$B"
  helm -n $NS get values $REL -o yaml > "$B/values.yaml"
  POD=$(kubectl -n $NS get pod -l app.kubernetes.io/name=grafana,app.kubernetes.io/instance=$REL -o name | head -1)
  kubectl -n $NS exec "$POD" -c grafana -- sh -c 'cat /var/lib/grafana/grafana.db' > "$B/grafana.db"
  [ -s "$B/grafana.db" ] || { echo "Database backup is empty - stopping, nothing changed"; exit 1; }
  echo "Backup: $B ($(du -h "$B/grafana.db" | cut -f1) database + Helm values; dashboards in ~/grafana-dashboards-backup-*.tgz)"
  read -r -p "Upgrade Grafana to $TAG now? About 2 minutes offline. [y/N] " a; [[ $a =~ ^[Yy] ]] || { echo "Nothing changed."; exit 0; }
  helm upgrade $REL "$REPO/grafana" -n $NS --version "$VER" --reuse-values --set image.tag="$TAG" >/dev/null
  if ! kubectl -n $NS rollout status deploy/$REL --timeout=420s; then
    echo "Grafana did not start on $TAG - rolling back"; helm -n $NS rollback $REL; kubectl -n $NS rollout status deploy/$REL --timeout=300s; exit 1
  fi
  sleep 15; set +u; [ -f ~/.config/cabi/grafana.env ] && { set -a; . ~/.config/cabi/grafana.env; set +a; }
  V=$(curl -s https://internal-grafana.cabi.org/api/health | jq -r .version)
  N=$(curl -s -H "Authorization: Bearer ${GRAFANA_TOKEN:-}" "https://internal-grafana.cabi.org/api/search?type=dash-db&limit=5000" | jq length)
  echo "Live Grafana now $V, $N dashboards visible (was 71). Sign in (Microsoft and AD) and open the NOC and SOC to check."
  echo "Undo: ./grafana13-upgrade.sh --rollback   (database backup in $B if ever needed)"
  ;;
--rollback)
  # Grafana 13 updates its database on first start and 12.4 cannot read it back, so the 12.4 database is restored too
  B=$(ls -d ~/grafana-backup-2* 2>/dev/null | sort | tail -1); [ -s "$B/grafana.db" ] || { echo "No database backup found in ~/grafana-backup-*"; exit 1; }
  PVC=$(kubectl -n $NS get deploy $REL -o json | jq -r '.spec.template.spec.volumes[] | select(.persistentVolumeClaim) | .persistentVolumeClaim.claimName' | head -1)
  [ -n "$PVC" ] || { echo "Grafana has no persistent volume - nothing to restore; just: helm -n $NS rollback $REL"; exit 1; }
  read -r -p "Roll back to the previous Helm revision and restore the database from $B? Grafana offline ~3 minutes. [y/N] " a; [[ $a =~ ^[Yy] ]] || exit 0
  kubectl -n $NS scale deploy/$REL --replicas=0; kubectl -n $NS wait --for=delete pod -l app.kubernetes.io/instance=$REL --timeout=180s || true
  kubectl -n $NS run grafana-restore --image=alpine:3.20 --restart=Never --overrides="{\"spec\":{\"containers\":[{\"name\":\"r\",\"image\":\"alpine:3.20\",\"command\":[\"sleep\",\"600\"],\"volumeMounts\":[{\"name\":\"d\",\"mountPath\":\"/data\"}]}],\"volumes\":[{\"name\":\"d\",\"persistentVolumeClaim\":{\"claimName\":\"$PVC\"}}]}}"
  kubectl -n $NS wait --for=condition=Ready pod/grafana-restore --timeout=180s
  kubectl -n $NS exec -i grafana-restore -- sh -c 'cp /data/grafana.db /data/grafana.db.v13 2>/dev/null; cat > /data/grafana.db' < "$B/grafana.db"
  kubectl -n $NS exec grafana-restore -- sh -c 'chown 472:472 /data/grafana.db; ls -l /data/grafana.db'
  kubectl -n $NS delete pod grafana-restore --wait=true
  helm -n $NS rollback $REL && kubectl -n $NS scale deploy/$REL --replicas=1 && kubectl -n $NS rollout status deploy/$REL --timeout=300s
  echo "Back on: $(kubectl -n $NS get deploy $REL -o jsonpath='{.spec.template.spec.containers[?(@.name=="grafana")].image}') with the database from $B"
  ;;
*) sed -n '2,8p' "$0"; exit 1;;
esac

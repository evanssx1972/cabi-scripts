#!/usr/bin/env bash
# Installs the Polystat panel plugin (grafana-polystat-panel, by Grafana Labs) on the on-prem Grafana
# (Helm release "grafana", namespace monitoring) and, optionally, imports the Estate Honeycomb dashboard.
#   ~/scripts/install-polystat.sh             check what would change, ask, then install
#   ~/scripts/install-polystat.sh --check     only check (changes nothing)
# Run on kubernetes-master-01. Needs helm, kubectl, jq.
# How: adds the plugin to the release's "plugins:" Helm value with `helm upgrade --reuse-values`, keeping the
# chart version you already run. Plugins already in that list stay, and Infinity is added to the list if it is
# installed in the pod but not listed, so a pod restart can never lose it.
# Grafana restarts once (about a minute offline). Roll back with:  helm rollback grafana -n monitoring
set -euo pipefail
NS=monitoring
REL=grafana
PLUGIN=grafana-polystat-panel
KEEP=(yesoreyeram-infinity-datasource)      # plugins that must stay installed
MODE=${1:-}
for c in helm kubectl jq; do command -v $c >/dev/null || { echo "needs $c"; exit 1; }; done

echo "== Grafana release"
CHART=$(helm list -n $NS -f "^$REL\$" -o json | jq -r '.[0].chart // empty')     # e.g. grafana-9.0.0
[ -n "$CHART" ] || { echo "Helm release $REL not found in $NS"; exit 1; }
VER=${CHART##*-}
REPO=$(helm repo list -o json 2>/dev/null | jq -r '[.[] | select(.url | test("grafana.github.io/helm-charts|grafana-community"))][0].name // empty')
[ -n "$REPO" ] || { echo "No Grafana Helm repo configured. Add it:  helm repo add grafana https://grafana.github.io/helm-charts"; exit 1; }
echo "  release $REL, chart $CHART (repo '$REPO'), kept at version $VER"

GPOD=$(kubectl -n $NS get pod -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].metadata.name}')
INPOD=$(kubectl -n $NS exec "$GPOD" -c grafana -- ls /var/lib/grafana/plugins 2>/dev/null || true)
CUR=$(helm get values $REL -n $NS -o json | jq -c '.plugins // []')
echo "  plugins in Helm values: $(jq -r 'if length == 0 then "(none)" else join(", ") end' <<<"$CUR")"
echo "  plugins in the pod:     $(echo $INPOD | tr ' ' ',' | sed 's/,/, /g')"
PVC=$(helm get values $REL -n $NS -a -o json | jq -r '.persistence.enabled // false')
echo "  persistent storage:     $PVC"

if grep -qx "$PLUGIN" <<<"$INPOD" && jq -e --arg p "$PLUGIN" 'index($p) != null' <<<"$CUR" >/dev/null; then
  echo "  Polystat is already installed and in the Helm values - nothing to do."
  NEED=0
else
  NEED=1
  NEW=$(jq -c --arg p "$PLUGIN" '. + [$p]' <<<"$CUR")
  for k in "${KEEP[@]}"; do
    if grep -qx "$k" <<<"$INPOD"; then NEW=$(jq -c --arg p "$k" 'if index($p) then . else . + [$p] end' <<<"$NEW"); fi
  done
  NEW=$(jq -c 'unique' <<<"$NEW")
  echo
  echo "  Change: plugins: $CUR"
  echo "      ->  plugins: $NEW"
fi
[ "$MODE" = "--check" ] && { echo; echo "Check only - nothing changed."; exit 0; }

if [ "$NEED" = 1 ]; then
  echo
  read -r -p "Apply now? Grafana restarts once (about a minute offline). [y/N] " a
  [[ $a =~ ^[Yy] ]] || { echo "Nothing changed."; exit 0; }
  VALS=$(mktemp --suffix=.yaml); trap 'rm -f "$VALS"' EXIT
  jq -n --argjson p "$NEW" '{plugins: $p}' > "$VALS"          # JSON is valid YAML
  helm upgrade $REL "$REPO/grafana" -n $NS --version "$VER" --reuse-values -f "$VALS"
  echo "== Waiting for Grafana to restart"
  kubectl -n $NS rollout status deploy/$REL --timeout=300s
fi

echo "== Checking"
GPOD=$(kubectl -n $NS get pod -l app.kubernetes.io/name=grafana --field-selector=status.phase=Running -o jsonpath='{.items[0].metadata.name}')
for p in "$PLUGIN" "${KEEP[@]}"; do
  if kubectl -n $NS exec "$GPOD" -c grafana -- ls /var/lib/grafana/plugins 2>/dev/null | grep -qx "$p"; then
    echo "  $p: installed"
  else
    echo "  $p: NOT FOUND - check: kubectl -n $NS logs $GPOD -c grafana | grep -i plugin"
    echo "    (if the pod cannot reach grafana.com, allow https://grafana.com and storage.googleapis.com on the FortiGate)"
  fi
done

D="$(dirname "$0")/estate-honeycomb-dashboard.json"
if [ -s "$D" ] && [ -x "$(dirname "$0")/import-dashboard.sh" ]; then
  echo
  read -r -p "Import the Estate Honeycomb dashboard into '4. Servers, network & backups'? [y/N] " a
  [[ $a =~ ^[Yy] ]] && "$(dirname "$0")/import-dashboard.sh" "$D" "4. Servers, network & backups"
fi
echo "Done."

#!/usr/bin/env bash
# Adds Active Directory (LDAP) sign-in to the on-prem Grafana (https://internal-grafana.cabi.org).
# Microsoft (Entra ID) sign-in, anonymous viewing and the local break-glass "admin" all stay as they are;
# the login page gets a username/password box that checks AD (sAMAccountName + AD password).
#
#   ~/scripts/setup-grafana-ldap.sh --find-group <text>   list AD groups whose name contains <text> (to get their DNs)
#   ~/scripts/setup-grafana-ldap.sh --check               test certificates, the bind account, the groups and the test user; changes nothing
#   ~/scripts/setup-grafana-ldap.sh                       --check, then (after you confirm) apply and verify
#   ~/scripts/setup-grafana-ldap.sh --test <user>         ask Grafana how it sees an AD user (role, groups) - after setup
#   ~/scripts/setup-grafana-ldap.sh --remove              turn LDAP sign-in off again
#
# Settings: ~/.config/cabi/grafana-ldap.env (see grafana-ldap.env.example; chmod 600).
# Run on kubernetes-master-01. Needs: helm kubectl jq openssl ldapsearch (sudo apt install ldap-utils).
# What it changes: Secrets monitoring/grafana-ldap (ldap.toml, includes the bind password) and monitoring/grafana-ldap-ca,
# and the Helm release "grafana" (--reuse-values, same chart version): grafana.ini auth.ldap, ldap.existingSecret,
# one extra secret mount for the CA. Grafana restarts once. Undo: helm rollback grafana -n monitoring
set -euo pipefail
NS=monitoring
REL=grafana
G=${GRAFANA_URL:-https://internal-grafana.cabi.org}
ENVF="${CABI_ENV_DIR:-$HOME/.config/cabi}/grafana-ldap.env"
MODE=${1:-}
ARG=${2:-}
for c in helm kubectl jq openssl ldapsearch; do
  command -v $c >/dev/null || { echo "needs $c$([ $c = ldapsearch ] && echo ' (sudo apt install ldap-utils)')"; exit 1; }
done
[ -s "$ENVF" ] || { echo "Missing $ENVF - copy grafana-ldap.env.example there, fill it in, chmod 600"; exit 1; }
[ "$(stat -c %a "$ENVF")" = 600 ] || echo "WARNING: $ENVF should be chmod 600 (it holds a password)"
set -a; . "$ENVF"; set +a
LDAP_PORT=${LDAP_PORT:-636}
LDAP_CA_FILE=${LDAP_CA_FILE:-}
LDAP_CA_FILE=${LDAP_CA_FILE/#\~/$HOME}
: "${LDAP_HOSTS:?}" "${LDAP_BIND_DN:?}" "${LDAP_BIND_PASSWORD:?}" "${LDAP_BASE_DN:?}"
: "${LDAP_ADMIN_GROUP_DN:?}" "${LDAP_EDITOR_GROUP_DN:?}" "${LDAP_VIEWER_GROUP_DN:?}"
T=$(mktemp -d); chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
printf '%s' "$LDAP_BIND_PASSWORD" > "$T/pw"
FIRST=${LDAP_HOSTS%% *}
if [ -n "$LDAP_CA_FILE" ]; then
  [ -s "$LDAP_CA_FILE" ] || { echo "LDAP_CA_FILE $LDAP_CA_FILE not found"; exit 1; }
  export LDAPTLS_CACERT="$LDAP_CA_FILE"
else
  export LDAPTLS_REQCERT=never
fi
CHAIN="1.2.840.113556.1.4.1941"   # AD "in chain" rule = nested group membership
ls_() { ldapsearch -LLL -o ldif-wrap=no -H "ldaps://$FIRST:$LDAP_PORT" -D "$LDAP_BIND_DN" -y "$T/pw" "$@"; }

# ---------------------------------------------------------------- Grafana API (local admin, password from the Secret)
api() {
  local pw; pw=$(kubectl -n $NS get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)
  curl -s --max-time 30 -K <(printf 'user = "admin:%s"\n' "$pw") "$G$1"
}
test_user() {
  local u=$1
  echo "  Grafana's view of AD user '$u':"
  api "/api/admin/ldap/$u" > "$T/u.json" || true
  if jq -e '.name' "$T/u.json" >/dev/null 2>&1; then
    jq -r '"    name:  \(.name.ldapValue // "") \(.surname.ldapValue // "")   email: \(.email.ldapValue // "")",
           "    groups -> role: " + ([.roles[]? | "\(.groupDN // "?") -> \(.orgRole // "none")"] | join("; ")
                                     | if . == "" then "no mapped group - cannot sign in" else . end),
           "    Grafana server admin: \(.isGrafanaAdmin // false)"' "$T/u.json"
  else
    echo "    $(jq -r '.message // .' "$T/u.json" 2>/dev/null || cat "$T/u.json")"
  fi
}

# ---------------------------------------------------------------- --find-group / --test
if [ "$MODE" = "--find-group" ]; then
  [ -n "$ARG" ] || { echo "usage: $0 --find-group <part of the group name>"; exit 1; }
  ls_ -b "$LDAP_BASE_DN" "(&(objectClass=group)(cn=*$ARG*))" dn description | grep -E '^(dn|description):' || echo "no groups match '*$ARG*'"
  exit 0
fi
if [ "$MODE" = "--test" ]; then test_user "${ARG:?usage: $0 --test <username>}"; exit 0; fi

helm_target() {
  CHART=$(helm list -n $NS -f "^$REL\$" -o json | jq -r '.[0].chart // empty')
  [ -n "$CHART" ] || { echo "Helm release $REL not found in $NS"; exit 1; }
  VER=${CHART##*-}
  REPO=$(helm repo list -o json 2>/dev/null | jq -r '[.[] | select(.url | test("grafana.github.io/helm-charts|grafana-community"))][0].name // empty')
  [ -n "$REPO" ] || { echo "No Grafana Helm repo configured (helm repo add grafana https://grafana.github.io/helm-charts)"; exit 1; }
}

# ---------------------------------------------------------------- --remove
if [ "$MODE" = "--remove" ]; then
  helm_target
  jq -n '{"grafana.ini": {"auth.ldap": {enabled: false}}, ldap: {enabled: false}}' > "$T/v.yaml"
  helm upgrade $REL "$REPO/grafana" -n $NS --version "$VER" --reuse-values -f "$T/v.yaml"
  kubectl -n $NS rollout status deploy/$REL --timeout=300s
  kubectl -n $NS delete secret grafana-ldap --ignore-not-found
  echo "LDAP sign-in is off. (Secret grafana-ldap-ca and its mount are left in place - harmless.)"; exit 0
fi

# ---------------------------------------------------------------- checks (read-only)
PROBLEMS=0
bad() { echo "  PROBLEM: $*"; PROBLEMS=$((PROBLEMS+1)); }

echo "== Domain controllers (LDAPS $LDAP_PORT)"
for h in $LDAP_HOSTS; do
  CA_OPT=(); [ -n "$LDAP_CA_FILE" ] && CA_OPT=(-CAfile "$LDAP_CA_FILE")
  if ! OUT=$(timeout 15 openssl s_client -connect "$h:$LDAP_PORT" -servername "$h" "${CA_OPT[@]}" </dev/null 2>/dev/null) \
     || ! grep -q 'BEGIN CERT' <<<"$OUT"; then
    bad "$h:$LDAP_PORT not reachable from the master over TLS (DC down, LDAPS certificate missing, or firewall)"; continue
  fi
  CERT=$(sed -n '/BEGIN CERT/,/END CERT/p' <<<"$OUT")
  EXP=$(openssl x509 -noout -enddate <<<"$CERT" 2>/dev/null | cut -d= -f2)
  ISS=$(openssl x509 -noout -issuer <<<"$CERT" 2>/dev/null | sed 's/^issuer= *//')
  VR=$(grep -m1 'Verify return code' <<<"$OUT" | sed 's/.*Verify return code: //')
  echo "  $h: certificate from '$ISS', expires $EXP"
  if [ -n "$LDAP_CA_FILE" ]; then
    if [[ $VR == 0* ]]; then echo "    verified against $(basename "$LDAP_CA_FILE"): OK"
    else bad "$h certificate does not verify with $LDAP_CA_FILE ($VR)"; fi
  fi
  openssl x509 -noout -checkend $((30*86400)) <<<"$CERT" >/dev/null 2>&1 || echo "    WARNING: certificate expires within 30 days"
done
[ -z "$LDAP_CA_FILE" ] && echo "  WARNING: no LDAP_CA_FILE - Grafana will not check the DCs' certificates (ssl_skip_verify = true)."

echo "== Bind account"
if WHO=$(ldapwhoami -H "ldaps://$FIRST:$LDAP_PORT" -D "$LDAP_BIND_DN" -y "$T/pw" 2>&1); then
  echo "  $LDAP_BIND_DN: bind OK ($WHO)"
else
  bad "cannot bind as $LDAP_BIND_DN on $FIRST: $WHO"
fi

echo "== Groups"
for v in ADMIN EDITOR VIEWER; do
  dn_var="LDAP_${v}_GROUP_DN"; dn=${!dn_var}
  n=$(ls_ -s base -b "$dn" "(objectClass=group)" dn 2>/dev/null | grep -c '^dn:' || true)
  if [ "$n" = 1 ]; then
    cnt=$(ls_ -b "$LDAP_BASE_DN" "(&(objectCategory=person)(objectClass=user)(memberOf:$CHAIN:=$dn))" sAMAccountName 2>/dev/null \
          | grep -c '^sAMAccountName:' || true)
    printf '  %-6s %s  (%s users, nested included)\n' "$v" "$dn" "$cnt"
  else
    bad "$v group not found: $dn  (try: $0 --find-group grafana)"
  fi
done

if [ -n "${LDAP_TEST_USER:-}" ]; then
  echo "== Test user $LDAP_TEST_USER"
  UDN=$(ls_ -b "$LDAP_BASE_DN" "(sAMAccountName=$LDAP_TEST_USER)" dn 2>/dev/null | sed -n 's/^dn: //p' | head -1 || true)
  if [ -z "$UDN" ]; then
    bad "user $LDAP_TEST_USER not found under $LDAP_BASE_DN"
  else
    echo "  $UDN"
    ROLE=none
    for v in VIEWER EDITOR ADMIN; do       # last match wins here = highest role, same as Grafana's first-match on Admin, Editor, Viewer
      dn_var="LDAP_${v}_GROUP_DN"
      if ls_ -b "$LDAP_BASE_DN" "(&(sAMAccountName=$LDAP_TEST_USER)(memberOf:$CHAIN:=${!dn_var}))" dn 2>/dev/null | grep -q '^dn:'; then ROLE=$v; fi
    done
    echo "  would sign in as: $ROLE"
    [ "$ROLE" = none ] && echo "  (not in any of the three groups - LDAP sign-in would be refused)"
  fi
fi

echo "== From inside the cluster"
GPOD=$(kubectl -n $NS get pod -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].metadata.name}')
if kubectl -n $NS exec "$GPOD" -c grafana -- sh -c "command -v nc" >/dev/null 2>&1; then
  for h in $LDAP_HOSTS; do
    if kubectl -n $NS exec "$GPOD" -c grafana -- sh -c "nc -z -w 5 $h $LDAP_PORT" >/dev/null 2>&1; then
      echo "  Grafana pod -> $h:$LDAP_PORT: open"
    else
      bad "Grafana pod cannot reach $h:$LDAP_PORT (pod DNS, network or firewall)"
    fi
  done
else
  echo "  (no nc in the Grafana image - not tested from the pod; the status check after applying covers it)"
fi

echo "== Current Grafana settings"
CUR=$(helm get values $REL -n $NS -o json)
echo "  LDAP enabled now:    $(jq -r '."grafana.ini"."auth.ldap".enabled // false' <<<"$CUR")"
DLF=$(jq -r '."grafana.ini".auth.disable_login_form // false' <<<"$CUR")
echo "  login form disabled: $DLF$([ "$DLF" = true ] && echo '  -> will be turned back on (LDAP needs the username/password box)' || true)"

if [ "$PROBLEMS" -gt 0 ]; then echo; echo "$PROBLEMS problem(s) - fix them and run again. Nothing changed."; exit 1; fi
[ "$MODE" = "--check" ] && { echo; echo "All checks passed. Check only - nothing changed."; exit 0; }

# ---------------------------------------------------------------- build ldap.toml
s() { jq -Rn --arg v "$1" '$v'; }    # JSON string = valid TOML basic string (quotes and backslashes escaped)
FILTER="(&(sAMAccountName=%s)(|(memberOf:$CHAIN:=$LDAP_ADMIN_GROUP_DN)(memberOf:$CHAIN:=$LDAP_EDITOR_GROUP_DN)(memberOf:$CHAIN:=$LDAP_VIEWER_GROUP_DN)))"
{
  echo "# Generated by setup-grafana-ldap.sh on $(date '+%F %R') - change grafana-ldap.env and re-run instead of editing."
  echo "[[servers]]"
  echo "host = $(s "$LDAP_HOSTS")"
  echo "port = $LDAP_PORT"
  echo "use_ssl = true"
  echo "start_tls = false"
  if [ -n "$LDAP_CA_FILE" ]; then
    echo "ssl_skip_verify = false"
    echo 'root_ca_cert = "/etc/grafana/ldap-ca/ca.pem"'
  else
    echo "ssl_skip_verify = true"
  fi
  echo "bind_dn = $(s "$LDAP_BIND_DN")"
  echo "bind_password = $(s "$LDAP_BIND_PASSWORD")"
  echo "timeout = 10"
  echo "# only members (incl. nested) of the three Grafana groups are found, so nobody else can sign in"
  echo "search_filter = $(s "$FILTER")"
  echo "search_base_dns = [$(s "$LDAP_BASE_DN")]"
  echo "# every group the user is in, directly or through other groups"
  echo "group_search_filter = $(s "(&(objectClass=group)(member:$CHAIN:=%s))")"
  echo "group_search_base_dns = [$(s "$LDAP_BASE_DN")]"
  echo 'group_search_filter_user_attribute = "dn"'
  echo
  echo "[servers.attributes]"
  echo 'name = "givenName"'
  echo 'surname = "sn"'
  echo 'username = "sAMAccountName"'
  echo 'member_of = "dn"'
  echo 'email = "mail"'
  echo
  echo "# first match wins - highest role first"
  echo "[[servers.group_mappings]]"
  echo "group_dn = $(s "$LDAP_ADMIN_GROUP_DN")"
  echo 'org_role = "Admin"'
  echo "grafana_admin = true"
  echo
  echo "[[servers.group_mappings]]"
  echo "group_dn = $(s "$LDAP_EDITOR_GROUP_DN")"
  echo 'org_role = "Editor"'
  echo
  echo "[[servers.group_mappings]]"
  echo "group_dn = $(s "$LDAP_VIEWER_GROUP_DN")"
  echo 'org_role = "Viewer"'
} > "$T/ldap.toml"
# Grafana will not start with an invalid ldap.toml, so check it first where possible
if python3 -c 'import tomllib' 2>/dev/null; then
  python3 -c 'import sys, tomllib; tomllib.load(open(sys.argv[1], "rb"))' "$T/ldap.toml" \
    || { echo "Generated ldap.toml is not valid TOML - nothing changed."; exit 1; }
  echo "== ldap.toml generated and syntax-checked:"
else
  echo "== ldap.toml generated (python3 here is older than 3.11, so not syntax-checked):"
fi
sed 's/^bind_password = .*/bind_password = "********"/; s/^/    /' "$T/ldap.toml"

# ---------------------------------------------------------------- Helm values (merged with what is there now)
helm_target
MOUNTS=$(jq -c '.extraSecretMounts // []' <<<"$CUR")
if [ -n "$LDAP_CA_FILE" ]; then
  MOUNTS=$(jq -c 'map(select(.name != "ldap-ca")) + [{name: "ldap-ca", secretName: "grafana-ldap-ca", mountPath: "/etc/grafana/ldap-ca", readOnly: true}]' <<<"$MOUNTS")
fi
jq -n --argjson m "$MOUNTS" '{
  "grafana.ini": {
    "auth.ldap": {enabled: true, allow_sign_up: true, config_file: "/etc/grafana/ldap.toml", skip_org_role_sync: false},
    auth: {disable_login_form: false}
  },
  ldap: {enabled: true, existingSecret: "grafana-ldap"},
  extraSecretMounts: $m
}' > "$T/values.yaml"
echo
echo "== Helm change to release $REL (chart $CHART from '$REPO', --reuse-values):"
jq . "$T/values.yaml" | sed 's/^/    /'
echo
read -r -p "Apply now? Grafana restarts once (about a minute offline). [y/N] " a
[[ $a =~ ^[Yy] ]] || { echo "Nothing changed."; exit 0; }

kubectl -n $NS create secret generic grafana-ldap --from-file=ldap-toml="$T/ldap.toml" --dry-run=client -o yaml | kubectl apply -f -
if [ -n "$LDAP_CA_FILE" ]; then
  kubectl -n $NS create secret generic grafana-ldap-ca --from-file=ca.pem="$LDAP_CA_FILE" --dry-run=client -o yaml | kubectl apply -f -
fi
helm upgrade $REL "$REPO/grafana" -n $NS --version "$VER" --reuse-values -f "$T/values.yaml"
# the Secret's contents aren't part of the pod spec, so restart to pick up a changed password/group on a re-run
kubectl -n $NS rollout restart deploy/$REL >/dev/null
if ! kubectl -n $NS rollout status deploy/$REL --timeout=300s; then
  echo "Grafana did not start - rolling back."
  kubectl -n $NS logs deploy/$REL -c grafana --tail=40 2>/dev/null | grep -iE "ldap|error" || true
  helm rollback $REL -n $NS
  kubectl -n $NS rollout status deploy/$REL --timeout=300s
  exit 1
fi

echo "== Verifying"
sleep 10
api "/api/admin/ldap/status" | jq -r '.[]? | "  \(.host):\(.port)  " + (if .available then "connected" else "NOT CONNECTED - \(.error)" end)' || true
[ -n "${LDAP_TEST_USER:-}" ] && test_user "$LDAP_TEST_USER"
echo
echo "Done. Test in a private window: $G -> sign in with your AD username (e.g. s.evans) and AD password."
echo "Administration > Authentication > LDAP shows the connection and can test any user."
echo "Undo: helm rollback $REL -n $NS   (or: $0 --remove)"

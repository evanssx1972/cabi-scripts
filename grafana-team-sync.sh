#!/usr/bin/env bash
# Keeps Grafana team membership the same as AD group membership (Grafana OSS has no built-in LDAP team sync).
#   ~/scripts/grafana-team-sync.sh            show what would change (changes nothing)
#   ~/scripts/grafana-team-sync.sh --apply    make the changes
# Cron on kubernetes-master-01 (every 10 minutes):
#   */10 * * * * /home/its/scripts/grafana-team-sync.sh --apply >> /home/its/aks-health/grafana-team-sync.log 2>&1
# AD access: the same read-only account and CA as setup-grafana-ldap.sh (~/.config/cabi/grafana-ldap.env).
# Grafana access: the local "admin" account (password read from the Kubernetes secret, never printed).
# Nested groups count. People appear in Grafana only after their first sign-in (AD or Microsoft); until then they
# are listed as "not signed in yet" and added on the next run after they sign in.
# Only the teams listed below are touched, and for those the AD group is the master: members not in the group are removed.
set -euo pipefail
umask 077

# ---------------------------------------------------------------- settings: Grafana team | AD group DN
read -r -d '' SYNC <<'EOF' || true
Senior Management|CN=Grafana-SeniorMgmt,OU=IT Dept,OU=Security Groups,OU=Groups,OU=Active Directory - Global,DC=cabi,DC=org
EOF
# ---------------------------------------------------------------- end of settings

APPLY=${1:-}
DO() { [ "$APPLY" = "--apply" ]; }
NS=monitoring
G=${GRAFANA_URL:-https://internal-grafana.cabi.org}
ENVF="${CABI_ENV_DIR:-$HOME/.config/cabi}/grafana-ldap.env"
export PATH="$PATH:/usr/local/bin:/snap/bin"
[ -s "$ENVF" ] || { echo "Missing $ENVF"; exit 1; }
set -a; . "$ENVF"; set +a
LDAP_CA_FILE=${LDAP_CA_FILE:-}; LDAP_CA_FILE=${LDAP_CA_FILE/#\~/$HOME}
if [ -n "$LDAP_CA_FILE" ]; then export LDAPTLS_CACERT="$LDAP_CA_FILE"; else export LDAPTLS_REQCERT=never; fi
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
printf '%s' "$LDAP_BIND_PASSWORD" > "$T/pw"
CHAIN="1.2.840.113556.1.4.1941"
echo "== $(date '+%F %T') ${APPLY:-(dry run)}"

# AD: users in the group (nested), as "sam<TAB>mail" lines; tries each DC in turn
ad_members() {
  local h
  for h in ${LDAP_HOSTS}; do
    if ldapsearch -LLL -o ldif-wrap=no -H "ldaps://$h:${LDAP_PORT:-636}" -D "$LDAP_BIND_DN" -y "$T/pw" -b "$LDAP_BASE_DN" \
         "(&(objectCategory=person)(objectClass=user)(!(userAccountControl:1.2.840.113556.1.4.803:=2))(memberOf:$CHAIN:=$1))" \
         sAMAccountName mail > "$T/ad.ldif" 2>"$T/ad.err"; then
      awk '/^dn:/{if(s!="")print tolower(s)"\t"tolower(m); s="";m=""} /^sAMAccountName:/{s=$2} /^mail:/{m=$2} END{if(s!="")print tolower(s)"\t"tolower(m)}' "$T/ad.ldif"
      return 0
    fi
  done
  echo "  ! AD lookup failed on all DCs: $(cat "$T/ad.err")" >&2; return 1
}

PW=$(kubectl -n $NS get secret grafana -o jsonpath='{.data.admin-password}' | base64 -d)
api() { curl -s --max-time 30 -K <(printf 'user = "admin:%s"\n' "$PW") -H 'Content-Type: application/json' "$@"; }
[ "$(api -o /dev/null -w '%{http_code}' "$G/api/user")" = 200 ] || { echo "Cannot log in to Grafana as admin - stopping."; exit 1; }
uri() { jq -rn --arg v "$1" '$v|@uri'; }

while IFS='|' read -r team dn; do
  [ -z "$team" ] && continue
  echo "-- team '$team'  <-  ${dn%%,*}"
  # the group must exist, otherwise an empty result would empty the team
  ldapsearch -LLL -o ldif-wrap=no -H "ldaps://${LDAP_HOSTS%% *}:${LDAP_PORT:-636}" -D "$LDAP_BIND_DN" -y "$T/pw" -s base -b "$dn" \
    "(objectClass=group)" dn 2>/dev/null | grep -q '^dn:' || { echo "  ! AD group not found: $dn - skipped"; continue; }
  AD=$(ad_members "$dn") || continue
  tid=$(api "$G/api/teams/search?name=$(uri "$team")" | jq -r --arg n "$team" '[.teams[] | select(.name == $n)][0].id // empty')
  if [ -z "$tid" ]; then
    echo "  CREATE  team $team"
    DO || { echo "  (team created on --apply; members added then)"; continue; }
    tid=$(api -X POST "$G/api/teams" -d "$(jq -cn --arg n "$team" '{name: $n}')" | jq -r '.teamId')
  fi
  CUR=$(api "$G/api/teams/$tid/members" | jq -c '[.[] | {id: .userId, login: (.login|ascii_downcase), email: ((.email // "")|ascii_downcase)}]')
  WANT_IDS=()
  # add
  while IFS=$'\t' read -r sam mail; do
    [ -z "$sam" ] && continue
    uid=""
    for k in "$sam" "$mail"; do
      [ -z "$k" ] && continue
      uid=$(api "$G/api/users/lookup?loginOrEmail=$(uri "$k")" | jq -r '.id // empty'); [ -n "$uid" ] && break
    done
    if [ -z "$uid" ]; then echo "  wait    $sam (${mail:-no email}) - not signed in to Grafana yet"; continue; fi
    WANT_IDS+=("$uid")
    if jq -e --argjson u "$uid" 'any(.[]; .id == $u)' <<<"$CUR" >/dev/null; then echo "  ok      $sam"; continue; fi
    echo "  ADD     $sam"
    DO && api -X POST "$G/api/teams/$tid/members" -d "{\"userId\":$uid}" | jq -r '"          " + .message'
  done <<<"$AD"
  # remove members no longer in the AD group
  KEEP=$(printf '%s\n' "${WANT_IDS[@]:-}" | jq -R 'select(. != "") | tonumber' | jq -sc .)
  jq -r --argjson k "$KEEP" '.[] | select(.id as $i | $k | index($i) | not) | "\(.id)\t\(.login)"' <<<"$CUR" |
  while IFS=$'\t' read -r uid login; do
    [ -z "$uid" ] && continue
    echo "  REMOVE  $login (not in the AD group any more)"
    DO && api -X DELETE "$G/api/teams/$tid/members/$uid" | jq -r '"          " + .message'
  done
done <<<"$SYNC"
DO || echo "Dry run - nothing changed. Run with --apply to make the changes."

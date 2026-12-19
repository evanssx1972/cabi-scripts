#!/usr/bin/env bash
# Fix "WARN identity apps: HTTP Error 400": Graph does not accept "status/errorCode ne 0" together with the service-principal
# filter. Read all app sign-ins for 24h instead and skip the successful ones in the script. Run on kubernetes-master-01 as its.
set -euo pipefail
D=~/admintools; mkdir -p "$D"; B="$D/login-collector-script-before-appsfix-$(date +%Y%m%d-%H%M).yaml"
kubectl -n monitoring get configmap login-collector-script -o yaml > "$B"
kubectl -n monitoring get configmap login-collector-script -o jsonpath='{.data.login-metrics\.py}' > "$D/login-metrics.py"
python3 - "$D/login-metrics.py" <<'PY'
import sys; p = sys.argv[1]; s = open(p).read(); n = 0
for old, new in (("signInEventTypes/any(t: t eq 'servicePrincipal') and status/errorCode ne 0 and createdDateTime ge {since}",
                  "signInEventTypes/any(t: t eq 'servicePrincipal') and createdDateTime ge {since}"),
                 ("'createdDateTime,appDisplayName,servicePrincipalName,appId,status,ipAddress', 10)",
                  "'createdDateTime,appDisplayName,servicePrincipalName,appId,status,ipAddress', 20)"),
                 ("        for r in rows:\n            k = (r.get('servicePrincipalName')",
                  "        for r in rows:\n            if code(r) == 0: continue\n            k = (r.get('servicePrincipalName')")):
    if old in s: s = s.replace(old, new, 1); n += 1
    elif new in s: print("already done:", new[:60])
    else: sys.exit("COULD NOT FIND: " + old[:80] + " - nothing changed")
compile(s, p, "exec"); open(p, "w").write(s); print(f"{n} change(s) made")
PY
kubectl -n monitoring create configmap login-collector-script --from-file=login-metrics.py="$D/login-metrics.py" --dry-run=client -o yaml | kubectl apply -f -
echo "rollback: kubectl apply -f $B"
J=login-now-$(date +%H%M%S); kubectl -n monitoring create job --from=cronjob/login-collector "$J"
kubectl -n monitoring wait --for=condition=complete "job/$J" --timeout=300s >/dev/null 2>&1 || true
kubectl -n monitoring logs "job/$J" | grep -E "WARN|identity|admin tools|pushed"

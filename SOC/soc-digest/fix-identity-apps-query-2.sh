#!/usr/bin/env bash
# Second fix for "WARN identity apps: HTTP Error 400". The same filter works from PowerShell, so the difference is the
# $select list - drop it for the app sign-ins query, and log Graph's error text if it still fails. Run on kubernetes-master-01.
set -euo pipefail
D=~/admintools; mkdir -p "$D"; B="$D/login-collector-script-before-appsfix2-$(date +%Y%m%d-%H%M).yaml"
kubectl -n monitoring get configmap login-collector-script -o yaml > "$B"
kubectl -n monitoring get configmap login-collector-script -o jsonpath='{.data.login-metrics\.py}' > "$D/login-metrics.py"
python3 - "$D/login-metrics.py" <<'PY'
import sys; p = sys.argv[1]; s = open(p).read(); n = 0
for old, new in (
    ('url = f"{base}/auditLogs/signIns?$top=999&$filter={urllib.parse.quote(flt)}&$select={sel}"; out = []; p = 0',
     'url = f"{base}/auditLogs/signIns?$top=999&$filter={urllib.parse.quote(flt)}" + (f"&$select={sel}" if sel else ""); out = []; p = 0'),
    ("'createdDateTime,appDisplayName,servicePrincipalName,appId,status,ipAddress', 20)", "'', 20)"),
    ("    except Exception as x: log('WARN identity apps:', x); ok = 0",
     "    except Exception as x: log('WARN identity apps:', x, (x.read()[:400] if hasattr(x, 'read') else b'').decode('utf-8', 'replace')); ok = 0")):
    if old in s: s = s.replace(old, new, 1); n += 1
    elif new in s: print("already done:", new[:60])
    else: sys.exit("COULD NOT FIND: " + old[:90] + " - nothing changed")
compile(s, p, "exec"); open(p, "w").write(s); print(f"{n} change(s) made")
PY
kubectl -n monitoring create configmap login-collector-script --from-file=login-metrics.py="$D/login-metrics.py" --dry-run=client -o yaml | kubectl apply -f -
echo "rollback: kubectl apply -f $B"
J=login-now-$(date +%H%M%S); kubectl -n monitoring create job --from=cronjob/login-collector "$J"
kubectl -n monitoring wait --for=condition=complete "job/$J" --timeout=300s >/dev/null 2>&1 || true
kubectl -n monitoring logs "job/$J" | grep -E "WARN|identity|admin tools|pushed"

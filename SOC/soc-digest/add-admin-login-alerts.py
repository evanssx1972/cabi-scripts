#!/usr/bin/env python3
"""Adds the Global Administrator sign-in alerts to PrometheusRule monitoring/cabi-login-alerts (group cabi.logins.admins),
the same as the executive team ones. Data: login_admin_* from login-metrics.py (16 Dec 2026 version).
  python3 add-admin-login-alerts.py            server dry run, changes nothing
  python3 add-admin-login-alerts.py --apply    backs up the rule to ~/admin-review/, then applies
Rollback: kubectl apply -f ~/admin-review/cabi-login-alerts-before-<time>.json"""
import json, os, subprocess, sys, time
NS = "monitoring"; APPLY = "--apply" in sys.argv; BK = os.path.expanduser("~/admin-review"); os.makedirs(BK, exist_ok=True)
def k(*a, inp=None):
    r = subprocess.run(["kubectl", "-n", NS, *a], input=inp, text=True, capture_output=True)
    if r.returncode: sys.exit(f"kubectl {' '.join(a[:3])} failed: {r.stderr.strip()}")
    return r.stdout
def clean(o):
    for f in ("resourceVersion", "uid", "creationTimestamp", "managedFields", "generation"): o["metadata"].pop(f, None)
    o["metadata"].get("annotations", {}).pop("kubectl.kubernetes.io/last-applied-configuration", None); o.pop("status", None); return o
L = {"severity": "warning", "team": "security"}
GROUP = {"name": "cabi.logins.admins", "rules": [
  {"alert": "GlobalAdminSignInFailed", "expr": 'max by (user, name) (login_admin_failures_24h{job="logins"}) > 0', "labels": L,
   "annotations": {"summary": "Global admin: {{ $labels.name }} ({{ $labels.user }}) has {{ $value | printf \"%.0f\" }} failed Entra ID sign-in(s) in the last 24h",
                   "description": "A Global Administrator account. A one-off typo is normal; repeated failures, other countries or several IPs mean someone is trying the password. SOC hub > Identity."}},
  {"alert": "GlobalAdminSignInRisky", "expr": 'max by (user, name) (login_admin_risky_24h{job="logins"}) > 0', "labels": {**L, "severity": "critical"},
   "annotations": {"summary": "Global admin: {{ $labels.name }} ({{ $labels.user }}) - MFA failed / sign-in blocked / account locked ({{ $value | printf \"%.0f\" }} in 24h)",
                   "description": "Right password but MFA failed, or Entra ID blocked or locked the sign-in. Contact the admin now; if it was not them, reset the password and revoke sessions."}},
  {"alert": "GlobalAdminSignInBurst", "expr": 'max by (user, name) (login_admin_failures_15m{job="logins"}) >= 5', "labels": {**L, "severity": "critical"},
   "annotations": {"summary": "Global admin: {{ $labels.name }} ({{ $labels.user }}) - {{ $value | printf \"%.0f\" }} failed sign-ins in 15 minutes",
                   "description": "Active password guessing against a Global Administrator. Check the source IPs on the Failed logins dashboard."}},
  {"alert": "GlobalAdminListUnavailable", "expr": 'max(login_section_ok{job="logins",section="admins"}) == 0', "for": "2h", "labels": L,
   "annotations": {"summary": "Failed-logins collector cannot list the Global Administrators",
                   "description": "Global admin sign-ins are not being watched. The collector's app needs RoleManagement.Read.Directory. kubectl -n monitoring logs job/<latest login-collector job>."}}]}
o = json.loads(k("get", "prometheusrule", "cabi-login-alerts", "-o", "json"))
if any(g["name"] == GROUP["name"] for g in o["spec"]["groups"]): sys.exit("Group cabi.logins.admins is already there - nothing to do.")
before = json.loads(json.dumps(o)); o["spec"]["groups"].append(GROUP)
print("  cabi-login-alerts: add group cabi.logins.admins (" + ", ".join(r["alert"] for r in GROUP["rules"]) + ")")
if not APPLY:
    k("apply", "--dry-run=server", "-f", "-", inp=json.dumps(clean(o))); sys.exit("Server dry run OK - nothing changed. Run again with --apply.")
f = f"{BK}/cabi-login-alerts-before-{time.strftime('%Y%m%d-%H%M')}.json"; open(f, "w").write(json.dumps(clean(before), indent=1))
print(k("apply", "-f", "-", inp=json.dumps(clean(o))).strip()); print("Backup:", f)

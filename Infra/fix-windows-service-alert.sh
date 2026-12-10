#!/usr/bin/env bash
# Fixes WindowsCriticalServiceStopped in the live PrometheusRule cabi-windows-alerts:
#  1. windows_exporter 0.32+ labels service metrics "service" (older: "name") - the old rule grouped by "name" and never fired.
#  2. Agents report EVERY Windows service. Updaters, RemoteRegistry, sppsvc, DoSvc... stop by design, so the alert only covers
#     an explicit list (WATCH below): Deploy-WindowsExporter.ps1's critical services + the services WhatsUp Gold watched.
#  3. "for: 20m" - Invoke-ServiceRemediation.ps1 (HQ-AUTO1, every 5 min) gets the first go at restarting a stopped service.
# Backup first; nothing else in the rule is changed. Re-run after editing WATCH.
#   ~/infra/fix-windows-service-alert.sh            (restore: kubectl apply -f <backup it prints>)
set -euo pipefail
BK=~/cabi-windows-alerts-backup-$(date +%F-%H%M).yaml
kubectl -n monitoring get prometheusrule cabi-windows-alerts -o yaml > "$BK"
echo "backup: $BK"
kubectl -n monitoring get prometheusrule cabi-windows-alerts -o json > /tmp/cabi-windows-alerts-live.json
python3 - <<'PY'
import json, sys
# services that alert: | between names, "." for a space, regex allowed (Heimdal.* = every Heimdal service)
WATCH = ("Netlogon|W32Time|WinRM|EventLog|Dnscache|LanmanServer|LanmanWorkstation|MpsSvc|NTDS|DNS|DFSR|Kdc|IsmServ|"
         r"MSSQLSERVER|MSSQL\$.*|SQLSERVERAGENT|SQLAgent\$.*|W3SVC|WAS|IISADMIN|Spooler|VeeamBackupSvc|VeeamTransportSvc|"
         "ds_agent|TMBMServer|Heimdal.*|FA_Scheduler|FCT.*|"
         "vmms|RapidRecoveryAgent|RapidRecoveryCore|osqueryd|WazuhSvc|DHCPServer|VeeamBrokerSvc|VeeamMountSvc|VeeamWebSvc|VeeamCatalogSvc|"
         "VeeamEnterpriseManagerSvc|VeeamRESTSvc|Ciphr.AD.Connector|ADConnectorSvc|ADSync|RebexBuruSftp|RebexBuruSftpWA|MSExchangeIS|"
         "PBIEgwService|Process.Scheduler.Service|ProcessService|PROPHIX.Workflow.Service|CompleteFTP|DreamLicenceServer|Tssdis|TScPubRPC")

def pick(metric, extra):
    sel = 'job="windows",%s' % extra
    return ('label_replace(%s{%s,service=~`(?i)(%s)`} or %s{%s,name=~`(?i)(%s)`}, "service", "$1", "name", "(.+)")'
            % (metric, sel, WATCH, metric, sel, WATCH))

EXPR = ("(max by (instance, service) (%s) == 0)\n  and on (instance, service)\n(max by (instance, service) (%s) == 1)"
        % (pick("windows_service_state", 'state="running"'), pick("windows_service_start_mode", 'start_mode="auto"')))

r = json.load(open("/tmp/cabi-windows-alerts-live.json"))
n = 0
for g in r["spec"]["groups"]:
    for rule in g["rules"]:
        if rule.get("alert") == "WindowsCriticalServiceStopped":
            rule["expr"] = EXPR
            rule["for"] = "20m"
            a = rule.setdefault("annotations", {})
            a["summary"] = "Critical service {{ $labels.service }} is not running on {{ $labels.instance }}"
            a["description"] = ("Set to start automatically but stopped for 20 minutes. Auto-restart (Invoke-ServiceRemediation.ps1 on HQ-AUTO1) "
                                "is not allowed for this service or did not work - see the NOC Automation tiles. Watched services: fix-windows-service-alert.sh.")
            n += 1
if not n: sys.exit("WindowsCriticalServiceStopped not found in cabi-windows-alerts - nothing changed")
for k in ("resourceVersion", "uid", "creationTimestamp", "generation", "managedFields", "annotations"): r["metadata"].pop(k, None)
json.dump(r, open("/tmp/cabi-windows-alerts.json", "w"), indent=1)
print("WindowsCriticalServiceStopped updated: %d watched service patterns, for 20m" % len(WATCH.split("|")))
PY
kubectl apply -f /tmp/cabi-windows-alerts.json
echo "The flood clears within a minute or two (alerts for services no longer watched resolve)."

#!/usr/bin/env python3
"""Which hub tab does each alert belong to?  One place for it - used by the NOC overview tiles and the 'cabi-noc' recording rule.
  python3 alert_areas.py            write cabi-noc-rules.yaml (dry run)
  python3 alert_areas.py --check    list every alert rule in Prometheus and the tab it lands on (needs GRAFANA_TOKEN);
                                    anything on 'Other' wants a pattern below
  python3 alert_areas.py --apply    write and kubectl apply cabi-noc-rules.yaml
The rule cabi:noc_alerts = every firing alert with two extra labels:
  area  the old broad areas (Kubernetes, Windows, Security, ...) - kept as they were for noc-digest.sh and the security map
  tab   the hub tab the alert belongs to (Exchange, Active Directory, Email security, ...) - drives the NOC overview tiles
Patterns are matched against the WHOLE alert name (Prometheus anchors them). Later lines win, so general first, specific last."""
import json, os, re, ssl, subprocess, sys, urllib.parse, urllib.request
import yaml

N, K8, DV, SC, SV, HL = "cabi-hub-noc", "cabi-hub-k8s", "cabi-hub-dev", "cabi-hub-soc", "cabi-hub-service", "cabi-hub-health"
# (group, tile name, hub uid, hub tab title, [(label, regex), ...])
TABS = [
 ("other",  "Other",               N,  "Alerts",            [("alertname", ".*")]),
 # ---- team catch-alls (specific names below override)
 ("soc",    "Security - other",    SC, "Overview",          [("team", "security")]),
 ("svc",    "Helpdesk",            SV, "Helpdesk",          [("team", "helpdesk"), ("alertname", "Freshservice.*")]),
 # ---- Kubernetes and cloud
 ("k8s",    "Kubernetes (on-prem)", K8, "Overview",          [("alertname", "(Kube|Node|etcd|Etcd|CPUThrottling|TargetDown|Prometheus|Alertmanager|CoreDNS|Config|Longhorn|CertManager|Cabi|K8s|Kubernetes|Capacity|Cluster|Pod|Container|Job|CronJob|Deployment|StatefulSet|DaemonSet|PersistentVolume|Volume|Health|Calico|MetalLB|Metallb|Ingress|Upgrade).*")]),
 ("k8s",    "AKS",                 K8, "AKS",               [("alertname", "(AKS|Aks).*"), ("cluster", "aks.*")]),
 ("k8s",    "Cloud cost",          HL, "Cost",              [("alertname", "(Azure|AzureCost|Cost|Budget|Aws|AWS|LogAnalytics).*")]),
 # ---- apps (Developers hub)
 ("dev",    "Apps and releases",   DV, "Status",            [("alertname", "(AppStopped|App[A-Z]|Release|Pipeline|Ado|ADO|BuildAgent|BuildAgents).*")]),
 ("dev",    "Traffic, queues and logs", DV, "Traffic and queues", [("alertname", "(Nginx|NGINX|RabbitMQ|Rabbitmq|Seq).*")]),
 ("dev",    "SQL Server",          DV, "SQL Server",        [("alertname", "(Mssql|MSSQL|MsSql|Sql|SQL).*")]),
 ("dev",    "MarkLogic",           DV, "MarkLogic",         [("alertname", "(MarkLogic|Marklogic|Linux|Rhel|RHEL).*")]),
 # ---- infrastructure (NOC hub)
 ("noc",    "Windows servers",     N,  "Servers",           [("alertname", "(Windows|Server[A-Z]|Reboot|Disk|LowDisk).*")]),
 ("noc",    "Websites and certificates", N, "Uptime",       [("alertname", ".*(Website|Site|Probe|Ssl|SSL|Certificate|Cert|Uptime|UptimeRobot|Blackbox).*")]),
 ("noc",    "Backups",             N,  "Backups",           [("alertname", ".*(Backup|Veeam|Snapshot).*")]),
 ("noc",    "Virtualisation and storage", N, "Virtualisation", [("alertname", "(VMware|Vmware|Datastore|ESXi|Esxi|VCenter|Vcenter|Vcd|VCD|Iomart|IOmart|ME5|Me5|SC[A-Z]|Compellent|San[A-Z]|SAN|HyperV|Hyperv).*")]),
 ("noc",    "Network",             N,  "Network",           [("alertname", "(WUG|Wug|WhatsUp|Whatsup|FortiGate|Fortigate|FortiSwitch|FortiAP|VMwareVcdEdge|VMwareVcdIpsec|Meraki|Circuit|Vpn|VPN|Site[A-Z]|Wan|WAN).*")]),
 ("noc",    "Active Directory",    N,  "Active Directory",  [("alertname", "(AD[A-Z]|DC[A-Z]|DomainController|Ldap|LDAP|Kerberos|Replication|Ntds|NTDS|Dns[A-Z]|DNS[A-Z]).*")]),
 ("noc",    "Exchange",            N,  "Exchange",          [("alertname", "Exchange.*")]),
 # ---- security (SOC hub) - after the NOC lines so Meraki security / Exchange-free names land here
 ("soc",    "Microsoft 365",       SC, "Microsoft",         [("alertname", "(Ms[A-Z]|MS[A-Z]|Defender|SecureScore|Intune|M365|O365).*")]),
 ("soc",    "Endpoints",           SC, "Endpoints",         [("alertname", "(Tv1|TV1|Trend|FortiClient|Forticlient|Ems|EMS|Endpoint).*")]),
 ("soc",    "Network threats",     SC, "Network threats",   [("alertname", "(Faz|FAZ|FortiAnalyzer|Fortianalyzer|MerakiIntrusion|MerakiMalware|MerakiIps|MerakiNewInternet|MerakiAdmin|Ips|IPS|Intrusion).*")]),
 ("soc",    "Vulnerabilities",     SC, "Vulnerabilities",   [("alertname", "(Nessus|Kev|KEV|Vuln|Cve|CVE|K8sCve).*")]),
 ("soc",    "Identity",            SC, "Identity",          [("alertname", "(Login|Logins|ExecTeam|Exec[A-Z]|FailedLogin|Entra|EntraApp|AppCredential|Credential|Risky|Password|Lockout|Mfa|MFA).*")]),
 ("soc",    "Email security",      SC, "Email",             [("alertname", "(Dmarc|DMARC|PowerDmarc|Esg|ESG|Mimecast|Phish|Spam|Spf|Dkim).*")]),
 ("soc",    "Patching",            SC, "Patching",          [("alertname", "(Heimdal|Patch|Patching|ServersCriticalUpdates|ServersMissingUpdates).*")]),
 ("soc",    "Compliance",          SC, "Cyber Essentials",  [("alertname", "(Nist|NIST|CyberEssentials|Ce[A-Z]|CE[A-Z]).*")]),
 # ---- service management
 ("svc",    "Estate",              SV, "Estate",            [("alertname", "(Laptop|Laptops|ServerEstate|Estate|Xensam|Pdq|PDQ|Eol|EOL|Lifecycle).*")]),
 ("svc",    "Work plan",           SV, "Work plan",         [("alertname", "(Workplan|WorkPlan|Planner).*")]),
 # ---- last: a stopped feed is a monitoring problem whatever system it is for
 ("noc",    "Monitoring feeds",    N,  "Monitoring",        [("alertname", ".*(CollectorDown|CollectorStale|Collector|MonitoringStale|NotRunning|Pushgateway|ScriptNotRunning).*")]),
]
GROUPS = [("noc", "Infrastructure (NOC)"), ("k8s", "Kubernetes and cloud"), ("dev", "Apps (Developers)"), ("soc", "Security (SOC)"),
          ("svc", "Service management"), ("other", "Everything else")]

# the original broad areas (unchanged names - noc-digest.sh and the security map use them), with the newer systems added
AREAS = [
 ("Other",      "alertname", ".*"),
 ("Kubernetes", "alertname", "(Kube|Node|etcd|Etcd|CPUThrottling|TargetDown|Prometheus|Alertmanager|CoreDNS|Config|Longhorn|CertManager|Cabi|K8s|Capacity|Cluster|RabbitMQ|Rabbitmq|Nginx|NGINX|Seq|AppStopped|Pod|Container|Job|CronJob|Deployment|StatefulSet|DaemonSet|PersistentVolume|Health).*"),
 ("Websites",   "alertname", ".*(Website|Site|Probe|Ssl|SSL|Certificate|Cert|Uptime|Blackbox).*"),
 ("AKS",        "alertname", "(AKS|Aks).*"),
 ("AKS",        "cluster",   "aks.*"),
 ("Windows",    "alertname", "(Windows|AD[A-Z]|DC[A-Z]|DomainController|Exchange|Mssql|MSSQL|MarkLogic|Linux).*"),
 ("Storage & VMware", "alertname", "(VMware|Vmware|Datastore|ESXi|Esxi|VCenter|Vcenter|ME5|SC[A-Z]|Vcd|Iomart).*"),
 ("Network",    "alertname", "(WUG|Wug|WhatsUp|Whatsup|FortiGate|FortiSwitch|FortiAP|VMwareVcdEdge|VMwareVcdIpsec|Meraki).*"),
 ("Backups",    "alertname", ".*(Backup|Veeam|Snapshot).*"),
 ("Security",   "alertname", "(Ms|MS|Defender|SecureScore|Faz|FAZ|FortiClient|Ems|EMS|Tv1|TV1|Trend|Nessus|Kev|KEV|Risky|Intune|Dmarc|PowerDmarc|Login|ExecTeam|Nist|Heimdal|MerakiIntrusion|MerakiMalware|MerakiIps|MerakiNewInternet|MerakiAdmin).*"),
 ("Security",   "team",      "security"),
 ("Helpdesk",   "alertname", "Freshservice.*"),
 ("Helpdesk",   "team",      "helpdesk"),
 ("Monitoring feeds", "alertname", ".*(CollectorDown|CollectorStale|Collector|MonitoringStale|ScriptNotRunning).*"),
]

def tab_link(hub, tab):
    slug = re.sub(r"-+", "-", re.sub(r"[^a-z0-9]+", "-", tab.lower())).strip("-")
    return f"/d/{hub}?dtab={slug}"

def rules():
    expr = 'ALERTS{alertstate="firing",alertname!~"Watchdog|InfoInhibitor"}'
    for area, lab, rx in AREAS:
        expr = f'label_replace({expr}, "area", "{area}", "{lab}", "{rx}")'
    for _, name, _, _, pats in TABS:
        for lab, rx in pats:
            expr = f'label_replace({expr}, "tab", "{name}", "{lab}", "{rx}")'
    return {"apiVersion": "monitoring.coreos.com/v1", "kind": "PrometheusRule",
            "metadata": {"name": "cabi-noc", "namespace": "monitoring", "labels": {"release": "prom-stack"}},
            "spec": {"groups": [{"name": "cabi.noc", "interval": "30s", "rules": [
                {"record": "cabi:noc_alerts", "expr": expr},
                {"record": "cabi:noc_alerts:severity", "expr": '(cabi:noc_alerts{severity="critical"} * 2) or (cabi:noc_alerts{severity="warning"} * 1) or (cabi:noc_alerts * 0)'}]}]}}

def classify(labels):
    """What the rule above does, in Python (for --check). Prometheus anchors regexes, so fullmatch."""
    area = tab = None
    for a, lab, rx in AREAS:
        if lab in labels and re.fullmatch(rx, labels[lab] or ""): area = a
    for _, name, _, _, pats in TABS:
        for lab, rx in pats:
            if lab in labels and re.fullmatch(rx, labels[lab] or ""): tab = name
    return area, tab

if __name__ == "__main__":
    HERE = os.path.dirname(os.path.abspath(__file__)); out = os.path.join(HERE, "cabi-noc-rules.yaml")
    with open(out, "w") as f:
        f.write("# Generated by alert_areas.py - firing alerts with 'area' (broad) and 'tab' (hub tab) labels for the NOC overview.\n"
                "# Edit the patterns in alert_areas.py, not this file.  kubectl apply -f cabi-noc-rules.yaml\n")
        yaml.safe_dump(rules(), f, sort_keys=False, width=100000)
    print(f"wrote {out}: {len(TABS)} tabs, {sum(len(t[4]) for t in TABS)} patterns")
    if "--check" in sys.argv:
        G = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/"); TOK = os.environ.get("GRAFANA_TOKEN") or sys.exit("GRAFANA_TOKEN not set")
        req = urllib.request.Request(f"{G}/api/datasources/proxy/uid/PBFA97CFB590B2093/api/v1/rules?type=alert", headers={"Authorization": f"Bearer {TOK}"})
        groups = json.load(urllib.request.urlopen(req, context=ssl.create_default_context(), timeout=60))["data"]["groups"]
        rows = {}
        for g in groups:
            for r in g["rules"]:
                if r["name"] in ("Watchdog", "InfoInhibitor"): continue
                labels = {"alertname": r["name"], **(r.get("labels") or {})}
                rows[r["name"]] = (classify(labels), labels.get("severity", ""), g["name"])
        by_tab = {}
        for name, ((area, tab), sev, grp) in rows.items(): by_tab.setdefault(tab, []).append((name, sev, area, grp))
        order = [t[1] for t in TABS[1:]] + ["Other"]
        for tab in order:
            if tab not in by_tab: continue
            print(f"\n== {tab}  ({len(by_tab[tab])})" + ("   <- add patterns for these in alert_areas.py" if tab == "Other" else ""))
            for name, sev, area, grp in sorted(by_tab[tab]): print(f"   {name:42} {sev:9} area={area:16} ({grp})")
        print(f"\n{len(rows)} alert rules, {len(by_tab.get('Other', []))} on 'Other'.")
    if "--apply" in sys.argv:
        r = subprocess.run(["kubectl", "apply", "-f", out], capture_output=True, text=True); print((r.stdout or r.stderr).strip())

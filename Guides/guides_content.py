# Plain-English "How to read this dashboard" guides (one per CABI dashboard) and descriptions for panels that had none.
# Format of each guide: what it's for / who, where to start, what normal looks like, what to do when something is red, related dashboards.
G = {}
def g(uid, purpose, start, normal, red, related=""):
    G[uid] = (f"**What it's for:** {purpose}\n\n**Start here:** {start}\n\n**Normal looks like:** {normal}\n\n**If something is red or amber:** {red}"
              + (f"\n\n**Related:** {related}" if related else "")
              + "\n\n*Hover the (i) on any tile or table for what it counts. Full guide: \"How to read our Grafana dashboards\" (IT Operations).*")

# ---- 0. Management
g("cabi-director", "the monthly IT Operations scorecard for the Director and CIO - one red/amber/green tile per measure, grouped into availability, security, backups, platform and capacity, work plan and helpdesk.",
  "the **Monthly summary** at the top (written once a month), then scan for red tiles.",
  "mostly green. Amber means 'watch this', red means 'needs a decision or action this month'. The limits for each colour are in each tile's (i).",
  "click the tile - it opens the detailed dashboard behind it. Note the cause and owner for the next management update.",
  "[Work plan](/d/cabi-workplan) · [Service Health Overview](/d/cabi-overview) · [SOC](/d/cabi-soc)")
g("cabi-workplan", "the IT Operations work plan 2026-2027: what the team is working on, what's late, and whether there is enough capacity.",
  "the **Needs attention** and **Due in the next three weeks** tables.",
  "few or no 'needs attention' tasks, and utilisation below about 85%. Figures update when Publish-WorkPlan.ps1 is run (see 'Data as of').",
  "open the task in Planner / the work plan workbook and agree a new date or owner. Over-utilised quarters mean something has to move.",
  "[Work plan - by engineer](/d/cabi-workplan-engineer) · [Director scorecard](/d/cabi-director)")
g("cabi-workplan-engineer", "one section per engineer for the projects update meeting - their active tasks, workload and what they're supporting on.",
  "pick people in **Engineer** at the top; each gets a section. Tiles click through to that person's tasks.",
  "'Needs attention' at 0 and workload this quarter at or below capacity.",
  "talk through the task in the meeting - new date, more help, or drop it. Update the work plan workbook and re-publish.",
  "[IT Operations work plan](/d/cabi-workplan)")
g("cabi-aks-cost", "what the production AKS cluster (and the whole Azure subscription) costs: month to date, projection, and where the money goes - especially Log Analytics.",
  "**Projected per month** vs **Last month**.",
  "projection close to last month. Spikes in 'Daily cost by resource group' usually line up with a change or a new resource.",
  "check **Top 20 resources** and the Log Analytics section - the 'How to cut the Log Analytics bill' panel lists the biggest savings first.",
  "[AKS Health](/d/cabi-aks-health) · [AKS Performance](/d/cabi-aks-perf)")
# ---- 1. Start here
g("cabi-overview", "one page for everything IT Operations watches - on-prem Kubernetes, AKS, WhatsUp Gold, UptimeRobot and internal sites.",
  "the **Overall** tile. If it isn't ALL OK, the coloured tile to its right says which area.",
  "everything green and 'What needs attention' empty.",
  "click the red tile to open that area's dashboard; the **What needs attention** table names the device, site or check.",
  "[NOC](/d/cabi-noc) · [Alerts](/d/cabi-alerts)")
g("cabi-dev-status", "a simple view for developers: is the platform OK, can I deploy, are my apps healthy. Pick the environment at the top.",
  "**Platform**, then the **Can I deploy?** row.",
  "all green; 'What's wrong right now' empty.",
  "if a platform item (build agents, registry, Helm repo, ingress) is red, tell the Platform team - nothing to fix in your app. If only your app is red, check its pods and logs (Seq).",
  "[Kubernetes Health](/d/cabi-k8s-health) · [Seq application logs](/d/cabi-seq) · [Release Tracker](/d/cabi-releases)")
# ---- 2. Apps & releases
g("cabi-uptimerobot", "website and service availability as seen from **outside** CABI (UptimeRobot, public websites account).",
  "**Down** and the **All monitors** table.",
  "Down = 0, 30-day uptime 99.9%+, response times steady.",
  "check if the site is down for everyone (try it yourself, check the NGINX dashboard). Down from outside but fine inside usually means DNS, certificates or the firewall.",
  "[NGINX](/d/cabi-nginx) · [Operations uptime](/d/cabi-uptimerobot-ops)")
g("cabi-uptimerobot-ops", "availability of operations services as seen from outside CABI (UptimeRobot, operations account).",
  "**Down** and the **All monitors** table.", "Down = 0 and response times steady.",
  "open the monitor in UptimeRobot for the error, then the system's own dashboard.", "[External uptime (websites)](/d/cabi-uptimerobot) · [Service Health Overview](/d/cabi-overview)")
g("cabi-jobs", "Kubernetes scheduled jobs (CronJobs): did they run, did they succeed, how long they took and when they run next.",
  "**Last run failed** and **Never succeeded**.", "both 0; 'Failed jobs present' 0.",
  "find the CronJob in the table, then `kubectl -n <namespace> logs job/<job name>` for the error.", "[Kubernetes Health](/d/cabi-k8s-health)")
g("cabi-nginx", "traffic, errors and response times for every site behind NGINX, on-prem and AKS.",
  "**Server errors (5xx)** and **Response time (95%)**.", "5xx close to 0, response times steady; 4xx is normally some background noise (bots, broken links).",
  "use the **Sites** table to find the site, then check its pods (Kubernetes Health) and its logs (Seq). A spike across all sites points at NGINX or the cluster itself.",
  "[Seq application logs](/d/cabi-seq) · [Release Tracker](/d/cabi-releases)")
g("cabi-rabbitmq", "RabbitMQ health on-prem and in AKS: nodes, alarms, message backlogs and resources.",
  "**Alarms** and **Messages waiting**.", "no alarms; queues drain (messages waiting goes up and down, not steadily up).",
  "a queue that only grows means its consumer app is down or too slow - check that app. Memory/disk alarms block publishers: free space or raise the limit.",
  "[Kubernetes Health](/d/cabi-k8s-health)")
g("cabi-releases", "what was released (on-prem and AKS), when, by whom, which version - and whether it's healthy afterwards.",
  "**Released in 24h and now unhealthy** and **Failed rollouts**.", "both 0.",
  "the 'Did the release make things worse?' table shows the app; roll back or ask the developer. 'Older version than latest release' = a rollback happened.",
  "[Seq application logs](/d/cabi-seq) · [Kubernetes Changes](/d/cabi-aks-changes)")
g("cabi-seq", "errors, warnings and log volume per application from production Seq.",
  "**Errors** and the **Errors by application** graph.", "a steady low level of errors; no single app climbing.",
  "**Most common errors and warnings** gives the message - open Seq (seq.cabi.org) filtered on that app for the detail.",
  "[NGINX](/d/cabi-nginx) · [Release Tracker](/d/cabi-releases)")
# ---- 3. Kubernetes & AKS
g("cabi-k8s-health", "live health of the on-prem Kubernetes cluster (and a summary of AKS): nodes, problem pods, critical services, certificates, etcd.",
  "the **Kubernetes Health** tile.", "green, 0 problem pods, 0 nodes not ready, health script ran recently.",
  "the tile next to it that's red names the area. Problem pods: `kubectl get pods -A | grep -v Running`. Node problems: check the node in Node Exporter Full.",
  "[K8s Maintenance](/d/k8s-maintenance) · [Jobs & CronJobs](/d/cabi-jobs)")
g("cabi-aks-health", "results of the AKS health script: overall status, component history, node updates and maintenance windows.",
  "**AKS health** and **Problems**.", "healthy, 0 problems, report less than a few hours old.",
  "the **Latest report** table says which component failed and why.", "[AKS Performance](/d/cabi-aks-perf) · [AKS Cost](/d/cabi-aks-cost)")
g("cabi-aks-perf", "AKS performance: node and pod CPU/memory use vs what's reserved, storage and network.",
  "**Nodes under pressure** and **Pods not healthy**.", "0 nodes under pressure; CPU/memory used well below reserved.",
  "a node under pressure evicts pods - find the hungry pods in 'Top 10 pods by memory/CPU'. Restarts: see 'Restarts in the last 24 hours' then the pod's logs.",
  "[AKS Health](/d/cabi-aks-health)")
g("k8s-maintenance", "routine maintenance status for Kubernetes: versions and support dates, Ubuntu patching, etcd backups, certificates, disk and deadlines.",
  "**Days to end of support** and the **Deadlines** table.", "supported versions, no nodes waiting for a reboot, etcd backup under 24 hours old, certificates not expiring soon.",
  "follow runbook-regular-maintenance.md for the item that's red (patch and reboot nodes one at a time, renew certificates, run the etcd backup).",
  "[Kubernetes Upgrade Readiness](/d/cabi-upgrade) · [Kubernetes Health](/d/cabi-k8s-health)")
g("cabi-aks-changes", "everything that changed on AKS and on-prem Kubernetes in the last 30 days - who changed what, releases, deletes, node changes.",
  "**...by people** and **Deletes**.", "changes mostly by pipelines and operators; few manual changes.",
  "unexpected manual changes or admin-credential downloads: find who in the tables and ask why.", "[Release Tracker](/d/cabi-releases)")
g("cabi-upgrade", "what must be fixed before upgrading on-prem and AKS to the next Kubernetes version.",
  "**Components to upgrade before 1.35** and **APIs due for removal still used**.", "both 0 before an upgrade is scheduled.",
  "work through the **Upgrade checklist** table top to bottom; the 'How to upgrade' row has the order.", "[K8s Maintenance](/d/k8s-maintenance)")
# ---- 4. Servers, network & storage
g("ad-domain-controllers", "health of every Active Directory domain controller: online, services, replication, authentication failures, DNS and certificates. Pick DCs at the top.",
  "**DCs offline**, **AD services down** and **Failing replication links**.", "all DCs online, services running, replication succeeding within the hour; failure counts steady.",
  "replication: `repadmin /showrepl <dc>` and `repadmin /replsummary`. Service down: restart it on the DC. A jump in Kerberos/NTLM failures: see the Failed logins dashboard for which accounts.",
  "[Failed logins](/d/cabi-failed-logins) · [Windows Server Health](/d/cabi-windows)")
g("cabi-backups", "backup status for Veeam, AKS (Azure Backup) and the on-prem Kubernetes cluster.",
  "**Jobs failed** and **Longest since a good backup**.", "0 failed jobs, every job successful within the last day, repositories under 85% full.",
  "**Last failure messages** gives the reason. Re-run the job in Veeam; repeated failures on one VM usually mean snapshot/VSS problems on that VM.",
  "[VMware](/d/cabi-vmware) · [Director scorecard](/d/cabi-director)")
g("cabi-network-hq", "the FortiGate firewalls (HQ HA pair and Silwood) and the FortiLink switches: HA, internet links, VPNs, switch health and ports. Pick sites at the top.",
  "the first row (firewall) then the second row (switches). Every tile clicks through to its detail.",
  "HA in sync, internet UP, all site VPNs up, 0 switches offline, 0 uplinks down.",
  "uplink or switch offline: check the cable/optic and the switch in FortiGate > WiFi & Switch Controller. HW faults: see the Switches table for PSU/fan. VPN down: VPN > IPsec Tunnels on the FortiGate.",
  "[NOC](/d/cabi-noc) · [Failed logins](/d/cabi-failed-logins)")
g("cabi-vmware", "vCenter: ESXi hosts, datastores, busiest VMs, VM problems and snapshots - plus the ME5 and Compellent SANs.",
  "**Hosts with a problem**, **Datastores over 85%** and **Snapshots older than 7 days**.", "0 / 0 / 0, and SAN pools well below 85%.",
  "full datastore or SAN pool: delete old snapshots first (they grow until deleted). Host problem: check it in vCenter.",
  "[Backups](/d/cabi-backups)")
g("cabi-wug", "device and monitor status from WhatsUp Gold.", "**Down** and **Monitors down right now**.", "0 down (some devices in maintenance is normal).",
  "check the device in WhatsUp Gold; many devices down at one site points at that site's link.", "[Network](/d/cabi-network-hq) · [Service Health Overview](/d/cabi-overview)")
g("cabi-windows", "Windows Server 2016-2025: CPU, memory, disk, services, updates, reboots and event log errors.",
  "**Not reporting**, **C: under 15%** and **Services down**.", "all servers reporting, no critical services down, C: drives above 15% free.",
  "not reporting = windows_exporter stopped or the server is off. Low C: drive: clear temp files / old logs. Pending reboots: schedule them in the next patch window.",
  "[Active Directory](/d/ad-domain-controllers) · [Backups](/d/cabi-backups)")
# ---- 5. Security
g("cabi-ms-security", "Microsoft security posture: Secure Score, Defender XDR incidents and alerts, Intune compliance, device risk and Entra ID risky users.",
  "**High-severity incidents** and **Risky users**.", "no open high-severity incidents, risky users dealt with, Secure Score steady or rising.",
  "open the incident in the Defender portal (click it in the table). Risky user: reset password / revoke sessions, then dismiss the risk in Entra.",
  "[SOC](/d/cabi-soc) · [Failed logins](/d/cabi-failed-logins)")
g("cabi-tv1", "Trend Vision One: Workbench alerts, endpoint agents and high-risk attack techniques.",
  "**Open critical + high** and **With problems**.", "no open critical/high alerts; endpoints with problems small and not growing.",
  "investigate the alert in Vision One (click it). Endpoints with problems: sensor disconnected or protection off - check the machine is on and the agent is running.",
  "[SOC](/d/cabi-soc) · [FortiClient](/d/cabi-forticlient)")
g("cabi-forticlient", "FortiClient endpoints: protection status from EMS and security events from FortiAnalyzer.",
  "**Problems**, **AV off** and **Malware 30d**.", "few problems; AV on everywhere; malware detections quarantined.",
  "AV off or old signatures: check the endpoint is online and synced to EMS. Malware: check the detection table - 'Action' should be quarantined/blocked.",
  "[SOC](/d/cabi-soc) · [Trend Vision One](/d/cabi-tv1)")
g("cabi-fortianalyzer", "FortiAnalyzer event-handler alerts from the FortiGates and FortiClient.",
  "**Critical alerts** and **Critical + high still open**.", "no critical alerts; high alerts handled within the day.",
  "the 'Recent critical and high alerts' table names the device, endpoint and user - investigate and acknowledge it in FortiAnalyzer > Incidents & Alerts.",
  "[SOC](/d/cabi-soc) · [Network](/d/cabi-network-hq)")
g("cabi-kev", "vulnerabilities known to be exploited in the wild (CISA KEV), highlighting the products CABI uses, plus Kubernetes CVEs.",
  "**Affects us - this week** and the **Exploited vulnerabilities in products we use** table.", "anything new that affects us has a patch planned.",
  "check if the affected version is in use (EOL catalogue / Nessus), patch or mitigate, and record it in the work plan.",
  "[Nessus](/d/cabi-nessus) · [EOL catalogue](/d/cabi-software-eol)")
g("cabi-nessus", "Nessus scan results focused on what matters: end-of-life software and known-exploited vulnerabilities.",
  "**EOL + known-exploited** and the **Priority** table.", "0 hosts in the priority table; scans recent (see Last scan).",
  "priority hosts first: patch, upgrade or isolate. Not credentialed scans miss a lot - fix credentials for hosts that aren't.",
  "[KEV](/d/cabi-kev) · [SOC](/d/cabi-soc)")
g("cabi-software-eol", "end-of-life catalogue of infrastructure software, with live lifecycle lookups.",
  "**Already EOL** and **EOL ≤ 6 months**.", "nothing already EOL without a plan; items due within 6 months are in the work plan.",
  "plan the upgrade/replacement in the work plan; 'products not yet mapped' need adding to product-map.csv.", "[Nessus](/d/cabi-nessus) · [KEV](/d/cabi-kev)")
g("cabi-entra-credentials", "expiry of Entra ID app secrets and certificates - things that break silently when they expire.",
  "**Expired** and **Expire within 30 days**.", "nothing expired; anything due within 30 days has an owner renewing it.",
  "renew the secret/certificate in Entra and update wherever the app uses it. Apps with no owner: assign one.",
  "[Failed logins](/d/cabi-failed-logins) ('App client secret expired' failures)")
g("cabi-failed-logins", "failed logins across Active Directory, Entra ID, the FortiGates (admin, Wi-Fi 802.1X, IPsec VPN) and Grafana, last 24 hours.",
  "the tiles, then the **Failed logins per 15 minutes** graph for spikes.",
  "a steady background of failures (old saved passwords, typos, internet scanners). 0 password-spray IPs and 0 firewall admin failures.",
  "one account failing from many places = guessing: check for a successful sign-in from the same IPs. One IP trying many accounts = password spray: block it. A service account failing steadily = an old password stored somewhere.",
  "[SOC](/d/cabi-soc) · [Active Directory](/d/ad-domain-controllers) · [Microsoft Security](/d/cabi-ms-security)")
# ---- 6. Helpdesk
g("cabi-freshservice", "open helpdesk tickets, service levels and ticket flow from Freshservice.",
  "**Unassigned**, **Past due** and **First response overdue**.", "nothing unassigned for long, few past due, created and resolved roughly balanced.",
  "assign unassigned tickets; past-due tickets need an update to the user or a new due date. Use the engineer section to balance workload.",
  "[Director scorecard](/d/cabi-director)")
g("cabi-contractors", "contractor/consultant AD accounts and when they expire.",
  "**Needs attention** and **Expires ≤ 7 days**.", "every account has an expiry date and a ticket link; nothing expired but still enabled.",
  "check with the account's sponsor (ticket link) whether to extend or disable. Fix 'Data issues' (missing expiry/ticket) in AD.",
  "[Helpdesk tickets](/d/cabi-freshservice)")
# ---- 7/8/9
g("cabi-alerts", "everything about alerts: what's firing, what fired recently, the noisiest alerts and whether alert emails work.",
  "**Critical alerts** and **Alert emails failed (24h)**.", "few criticals, emails working (0 failed).",
  "click an alert for what it means and how to fix it (runbook link). Noisy alerts that never need action should be tuned or removed.",
  "[NOC](/d/cabi-noc)")
g("cabi-grafana-usage", "who uses Grafana and how much - accounts, roles and activity.", "the account and activity tiles.", "most people as Viewers; only the Platform team as Editors or Admins.",
  "unused accounts can be removed; people with more rights than they need can be moved to Viewer.")
g("cabi-noc", "the NOC wall screen: every firing warning and critical alert from all monitored systems, by area.",
  "the **Critical** tile and the area tiles below it.", "all area tiles OK (green); 'Firing now' empty or only acknowledged items.",
  "click the area tile to open its dashboard; the **Firing now** table gives the alert and what's wrong. Acknowledge by silencing in Alertmanager so others know it's being handled.",
  "[SOC](/d/cabi-soc) · [Alerts](/d/cabi-alerts)")
g("cabi-soc", "the security operations view: what needs a person now, security posture, failed logins and the work queues from each security tool.",
  "the top row of tiles, then **Security alerts firing**.", "top row green; posture tiles steady; queues short.",
  "work the queues: Defender incidents, Trend alerts, FortiAnalyzer alerts, malware detections - click a name to open it in its console.",
  "[Failed logins](/d/cabi-failed-logins) · [Microsoft Security](/d/cabi-ms-security) · [NOC](/d/cabi-noc)")

# ---- descriptions for panels that had none: {uid: {panel title: description}}
D = {
 "ad-domain-controllers": {
  "Availability (online/offline)": "Whether Prometheus could reach each DC's exporter over time. Red bars = offline (DC down, exporter stopped or network).",
  "CPU utilisation": "CPU used per DC. Sustained high CPU on a DC slows logons for everyone at that site.",
  "Memory utilisation": "Memory used per DC. Above 90% for long periods: check what is running on the DC (it should only run AD/DNS).",
  "Service state history": "NTDS, DNS, Netlogon and DFSR running over time. Gaps = the service was stopped.",
  "Replication failures (consecutive)": "How many replication attempts in a row have failed, per partner. Should be 0. Check with repadmin /showrepl.",
  "Replication latency (time since last success)": "Time since each replication link last succeeded. Normally minutes; hours means changes (passwords, accounts) are not reaching that DC.",
  "Replication queue length": "Changes waiting to replicate. Normally near 0; a growing queue means replication is stuck or very slow.",
  "Kerberos / NTLM failures per 5m": "Authentication failures across the selected DCs. A sudden jump = an account with an old password, or password guessing - see Failed logins.",
  "Failed logons (4625) per 5m by DC": "Failed Windows logons recorded on each DC (event 4625).",
  "Account lockouts per 5m by DC": "Accounts locked out (event 4740), by the DC that recorded it.",
  "DNS queries / responses per second": "DNS load on each DC. Queries without matching responses point at DNS problems.",
  "DNS Server event log errors / warnings per 15m": "Errors and warnings from the DNS Server event log on each DC.",
  "Collector run time": "How long the AD collector takes on each DC. Rising run time can mean the DC is struggling."},
 "cabi-backups": {
  "VMs - latest state warning": "VMs whose most recent backup finished with a warning (backed up, but something needs checking).",
  "VMs - latest state failed": "VMs whose most recent backup failed - they may have no recent restore point.",
  "Scheduled jobs": "Veeam jobs that have a schedule (should match the number of jobs you expect to run).",
  "Backups last 24h - completed": "AKS backup jobs that completed (including with warnings) in the last 24 hours."},
 "cabi-contractors": {"Accounts expiring by month (next 12 months)": "How many contractor accounts expire in each of the next 12 months - plan sponsor reviews ahead of the busy months."},
 "cabi-kev": {
  "By area - last 30 days": "Exploited vulnerabilities added in the last 30 days for each product area on our watchlist.",
  "High / critical - last 12 months": "Kubernetes CVEs rated high or critical in the last 12 months.",
  "On-prem kubelet versions (nodes)": "Number of on-prem nodes on each kubelet version - all nodes should be on the same, supported version.",
  "Feed last read": "How long ago the Kubernetes CVE feed was last read."},
 "cabi-fortianalyzer": {
  "High alerts": "High-severity FortiAnalyzer alerts in the last 24 hours.", "Medium alerts": "Medium-severity FortiAnalyzer alerts in the last 24 hours.",
  "Alerts by severity (24h)": "FortiAnalyzer alerts in the last 24 hours, by severity."},
 "cabi-forticlient": {
  "By type, event and level": "FortiClient security events (last 24 hours) grouped by type, event and level.",
  "Endpoints with the most security events": "The endpoints reporting the most security events in the last 24 hours - start investigating at the top.",
  "System events by type and level": "FortiClient system (non-security) events in the last 24 hours, by type and level."},
 "cabi-freshservice": {
  "Open by group": "Open tickets per Freshservice group.", "Open by priority": "Open tickets by priority.", "Open by status": "Open tickets by status (Open, Pending, etc.).",
  "Open by category (top 10)": "The 10 categories with the most open tickets - recurring categories are candidates for a fix or knowledge article.",
  "Resolved by agent (7 days)": "Tickets each agent resolved in the last 7 days.", "Created by group (7 days)": "Tickets created for each group in the last 7 days.",
  "Resolved by group (7 days)": "Tickets each group resolved in the last 7 days."},
 "cabi-software-eol": {
  "Release cycles reaching EOL by year": "How many software versions in use reach end of life in each year - shows when upgrade work bunches up.",
  "Catalogue generated (UTC)": "When the EOL catalogue was last rebuilt (Run-EolCatalogue.ps1).",
  "$product": "Live lifecycle data for the product picked at the top, from endoflife.date."},
 "k8s-maintenance": {
  "AKS version": "Kubernetes version running on AKS.", "AKS upgrades available": "Newer Kubernetes versions AKS offers for this cluster.",
  "Security updates waiting": "Ubuntu security updates not yet installed, across all on-prem nodes. Patch in the next maintenance window.",
  "Nodes needing a reboot": "On-prem nodes that need a reboot to finish updates. Drain and reboot one at a time.",
  "Nodes the collector can't reach": "Nodes the maintenance collector couldn't SSH to - their patch figures are missing.",
  "Last etcd backup": "Whether the last etcd backup succeeded.", "Website certs not Ready": "cert-manager certificates that are not Ready - those sites may show certificate errors.",
  "Expiring < 30 days": "cert-manager certificates expiring within 30 days that haven't renewed yet.",
  "Root disk used": "Root disk used on each node. Above 85%: clear old images/logs.", "Memory used": "Memory used on each node.",
  "Fullest volumes (on-prem)": "The 10 fullest persistent volumes. Above 85%: expand the volume or clean up."},
 "cabi-ms-security": {
  "Open alerts by severity": "Open Defender XDR alerts by severity.", "Open incidents and high alerts over time": "Open incidents (by severity) and open high alerts over time - should trend down.",
  "Intune devices by OS and compliance": "Intune-managed devices by operating system and compliance state."},
 "cabi-tv1": {
  "Problems by type": "Trend endpoints with each kind of problem (sensor disconnected, protection off, out of date, ...).",
  "Type": "Trend-protected endpoints by type (desktop, server, ...).", "Operating systems": "Trend-protected endpoints by operating system.",
  "Agent versions": "Trend agent versions in use - old versions should be upgraded.", "Security policies": "Endpoints per Trend security policy.",
  "Endpoints with most high-risk techniques": "Endpoints with the most high-risk attack techniques observed in the last 24 hours - investigate the top ones first."},
 "cabi-windows": {
  "C: drive free space over time": "The 15 servers with the least C: drive free space, over time. Below 15% needs cleaning up.",
  "By severity": "Missing Windows updates by severity.", "By log and level": "Event log errors and warnings in the last 24 hours, by log and level."},
 "cabi-workplan-engineer": {"In progress": "Tasks owned by this person that are in progress."},
}

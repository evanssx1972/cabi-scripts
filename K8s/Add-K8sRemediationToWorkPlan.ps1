<#
.SYNOPSIS
  Adds the on-prem Kubernetes security remediation plan (audit of 10 Nov 2026) to Planner and the
  IT Operations work plan workbook.

.DESCRIPTION
  1. Planner (the source of truth):
     - creates 18 new tasks: one per item that needs its own change window, plus two checklist tasks for
       the quick items that need no change (Phase 0, and Phases 2-3). Each new task gets the next free
       W number, owners, dates, priority, labels and the audit detail in its notes;
     - updates 11 existing tasks that already cover part of the plan (W010, W187, W276, W283, W308,
       W311, W312, W313, W317, W318, W378): dates where the plan changes them, extra owners, labels,
       a note and a checklist. Nothing is removed. W283 and W311 were deferred and had no Planner task,
       so they're created with their existing W numbers.
     Tasks with the 'Change request' label get a draft Freshservice change from the nightly run once
     they start within 30 days.
  2. Workbook (needs Excel desktop on this PC; skip with -SkipWorkbook):
     - inserts a row for each new task at the end of the Platforms and DevOps section of 'Work plan',
       plus the matching 'Planner sync' row;
     - updates the reused rows (planned dates, notes, and Status (manual) Deferred > Not started).
  Safe to run again: tasks it already created are found by title and not created twice, and rows
  already in the workbook are left alone.

.EXAMPLE
  .\Add-K8sRemediationToWorkPlan.ps1 -WhatIf     # shows what it would do, changes nothing
  .\Add-K8sRemediationToWorkPlan.ps1
  .\Add-K8sRemediationToWorkPlan.ps1 -WorkbookOnly   # Planner already done; workbook rows only
.NOTES
  PowerShell 7, Microsoft.Graph.Authentication and ImportExcel (as for Sync-WorkPlanToPlanner.ps1).
  Close the workbook in Excel first (and on other PCs: co-authoring locks it).
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $Path = "$env:USERPROFILE\OneDrive - CABI\Documents - Systems Engineering\Team Planning\IT_Operations_Work_Plan_2026-2027.xlsx",
    [string] $PlanId = 'f2xOoLgQ2Ue1DqUju-JPrJcAH9O6',
    [switch] $SkipWorkbook,
    [switch] $WorkbookOnly,   # Planner is already done: only find the tasks and update the workbook
    [string] $OutFolder = $PSScriptRoot
)
$ErrorActionPreference = 'Stop'
$specJson = @'
{
 "new": [
  {
   "key": "K8S-P0",
   "w": null,
   "title": "On-prem K8s security: Phase 0 urgent fixes (no change needed)",
   "start": "2026-11-11",
   "due": "2026-11-20",
   "assign": "s.evans@cabi.org;M.Sharma@cabi.org;J.Brown@cabi.org;S.Steele@cabi.org",
   "priority": "Urgent",
   "labels": "Platforms & DevOps",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation U01, U07, U03, U05, U06, U13, U08.\n\nU01 Remove the Kubernetes Dashboard\nFindings: C2 (Critical). Owner: Steve Evans. 2026-11-11 to 2026-11-11. Service impact: None. Change request: No.\nHow: Delete ingress kubernetes-dashboard; delete ClusterRoleBinding admin-user; delete namespace kubernetes-dashboard. Use Headlamp/k9s locally instead.\nNotes: Open to 0.0.0.0/0 with a cluster-admin account. 15 minutes, no service impact.\n\nU07 Delete leftover node-debugger pods and unused legacy tokens\nFindings: M4, M5 (Medium). Owner: Manu Sharma. 2026-11-11 to 2026-11-11. Service impact: None. Change request: No.\nHow: kubectl -n default delete pod -l ... (16 node-debugger-* pods); delete service-account-token Secrets for coredns, kube-proxy, cattle.\nNotes: Quick win: removes root-on-node pod specs and three non-expiring tokens.\n\nU03 Test internet exposure of internal hosts\nFindings: H4, C2 (High). Owner: Jamie Brown. 2026-11-12 to 2026-11-12. Service impact: None. Change request: No.\nHow: From outside CABI (phone hotspot): curl -sk -o /dev/null -w '%{http_code}' --resolve <host>:443:86.12.136.206 https://<host>/ for dashboard, internal-seq, internal-grafana, development/staging-rabbitmq, *-tools.cabi.org, mailhog. Check FortiGate NAT for 10.10.4.71:22 and 10.10.4.126:5341.\nNotes: Any 200/302 = exposed to the internet.\n\nU05 Review cluster-admin bindings and remove stale ones\nFindings: H1 (High). Owner: Steve Evans. 2026-11-16 to 2026-11-17. Service impact: None. Change request: No.\nHow: 16 bindings for people, Rancher users and an Azure AD group. Confirm who still needs admin; delete the rest (kubectl delete clusterrolebinding admin-<name>-admin).\nNotes: Certificates can't be revoked; deleting the binding removes the rights. Do leavers first.\n\nU06 Rotate the shared its password; lock unused accounts\nFindings: H6 (High). Owner: Shawn Steele. 2026-11-16 to 2026-11-16. Service impact: None. Change request: No.\nHow: New its password on all 11 nodes, stored in RDM only. Lock elod, darius and other accounts not needed (passwd -l).\nNotes: its password unchanged since Feb 2020; full sudo on every node.\n\nU13 Give AppsDS the TLS settings for the F5 ingress\nFindings: X2 (Medium). Owner: Steve Evans. 2026-11-16 to 2026-11-16. Service impact: None. Change request: No.\nHow: Minimum TLS 1.2 (1.3 preferred), modern cipher suites only, HSTS on public sites, HTTP to HTTPS redirect. Agree before cutover.\nNotes: Earlier audit: TLS and certificate weaknesses. Cheap to get right during the migration.\n\nU08 Find and lock down users of the tfsbuildagent tokens\nFindings: C3 (Critical). Owner: Steve Evans. 2026-11-18 to 2026-11-20. Service impact: None. Change request: No.\nHow: List Azure DevOps service connections using the development/staging tfsbuildagent tokens; restrict who can edit them; check whether the leaver had access.\nNotes: Investigation now; the fix (P05) needs developers so runs in January.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning). Tick the checklist as each item is done.",
   "checklist": [
    "U01 Remove the Kubernetes Dashboard (Steve)",
    "U07 Delete leftover node-debugger pods and unused legacy tokens (Manu)",
    "U03 Test internet exposure of internal hosts (Jamie)",
    "U05 Review cluster-admin bindings and remove stale ones (Steve)",
    "U06 Rotate the shared its password; lock unused accounts (Shawn)",
    "U13 Give AppsDS the TLS settings for the F5 ingress (Steve)",
    "U08 Find and lock down users of the tfsbuildagent tokens (Steve)"
   ],
   "ids": [
    "U01",
    "U07",
    "U03",
    "U05",
    "U06",
    "U13",
    "U08"
   ],
   "owner": "Steve Evans",
   "support": "Manu Sharma; Jamie Brown; Shawn Steele",
   "effort": 5.0,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": false
  },
  {
   "key": "U02",
   "w": null,
   "title": "On-prem K8s: disable the old ingress-nginx admission webhook (U02)",
   "start": "2026-11-11",
   "due": "2026-11-11",
   "assign": "s.evans@cabi.org",
   "priority": "Urgent",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation U02.\n\nU02 Disable the admission webhook on the OLD ingress-nginx until F5 cutover\nFindings: C1 (Critical). Owner: Steve Evans. 2026-11-11 to 2026-11-11. Service impact: None. Change request: Yes.\nHow: Delete ValidatingWebhookConfiguration ingress-nginx-admission; remove --validating-webhook* args from the controller. Traffic unaffected.\nNotes: Closes IngressNightmare (CVE-2025-1974) while the old controller is still live. Skip only if the F5 cutover finishes this week.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "U02"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 0.5,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "U04",
   "w": null,
   "title": "On-prem K8s: restrict internal hosts to CABI IP ranges (U04)",
   "start": "2026-11-13",
   "due": "2026-11-16",
   "assign": "s.evans@cabi.org",
   "priority": "High",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation U04.\n\nU04 Restrict internal hosts to CABI IP ranges\nFindings: H4 (High). Owner: Steve Evans. 2026-11-13 to 2026-11-16. Service impact: Low. Change request: Yes.\nHow: Add whitelist-source-range (internal + VPN ranges) to Seq, Grafana, RabbitMQ, admin UIs, MailHog. Give AppsDS the same list for the F5 config.\nNotes: Urgent if U03 shows anything reachable.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "U04"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 1.0,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "U11",
   "w": null,
   "title": "On-prem K8s: security updates and reboot master-03, node-09 and others pending (U11)",
   "start": "2026-11-23",
   "due": "2026-11-25",
   "assign": "S.Steele@cabi.org",
   "priority": "High",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation U11.\n\nU11 Apply pending security updates and reboot master-03, node-09, node-11\nFindings: H6 (High). Owner: Shawn Steele. 2026-11-23 to 2026-11-25. Service impact: Low. Change request: Yes.\nHow: Rolling, one node at a time: cordon, drain, apt upgrade, reboot, uncordon (runbook-worker-node-reboot.md). 8 security updates each; 99 days uptime.\nNotes: Other 7 nodes only need a reboot for new kernels - do in the same window if time allows.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "U11"
   ],
   "owner": "Shawn Steele",
   "support": "",
   "effort": 1.5,
   "goal": "Goal 1: Improve Infrastructure Availability and Resilience",
   "changeRequest": true
  },
  {
   "key": "U09",
   "w": null,
   "title": "On-prem K8s: rotate the build-agent token before it expires on 10 Jan 2027 (U09)",
   "start": "2026-12-07",
   "due": "2026-12-08",
   "assign": "s.evans@cabi.org",
   "priority": "High",
   "labels": "Platforms & DevOps;Hard deadline;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation U09.\n\nU09 Rotate the build-agent token before it expires (10 Jan 2027)\nFindings: C3 (High). Owner: Steve Evans. 2026-12-07 to 2026-12-08. Service impact: Low. Change request: Yes.\nHow: Follow runbook-build-agent-token.md; move to a service-account token at the same time if possible.\nNotes: Hard deadline 10 Jan 2027 - before the mid-January start.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "U09"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 1.0,
   "goal": "Goal 4: Improve Service Management and Operational Efficiency",
   "changeRequest": true
  },
  {
   "key": "P02",
   "w": null,
   "title": "On-prem K8s: turn on API audit logging (P02)",
   "start": "2027-01-20",
   "due": "2027-01-21",
   "assign": "s.evans@cabi.org",
   "priority": "Medium",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation P02.\n\nP02 Turn on API audit logging\nFindings: M2 (Medium). Owner: Steve Evans. 2027-01-20 to 2027-01-21. Service impact: Change window. Change request: Yes.\nHow: Minimal audit policy (metadata level, RequestResponse for secrets/RBAC changes), 30 days / 10 files / 100 MB; ship to Seq or Loki.\nNotes: Same control-plane window as P01 if possible.\n\nNeeded before W315 (forward Kubernetes audit logs to the SIEM).\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "P02"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 1.0,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "P05",
   "w": null,
   "title": "On-prem K8s: replace tfsbuildagent / api-access with scoped deploy accounts (P05)",
   "start": "2027-01-18",
   "due": "2027-01-29",
   "assign": "s.evans@cabi.org",
   "priority": "Urgent",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation P05.\n\nP05 Replace tfsbuildagent / api-access with scoped deploy accounts\nFindings: C3 (Critical). Owner: Steve Evans. 2027-01-18 to 2027-01-29. Service impact: Change window. Change request: Yes.\nHow: One ServiceAccount per namespace with a deploy Role (no cluster-wide secrets/nodes); short-lived tokens; update ADO service connections; then delete the 2 legacy token Secrets and ClusterRoleBinding api-access.\nNotes: Needs developers to test each pipeline.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "P05"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 5.0,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "P06",
   "w": null,
   "title": "On-prem K8s: harden the build agents (P06)",
   "start": "2027-02-01",
   "due": "2027-02-05",
   "assign": "s.evans@cabi.org",
   "priority": "High",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation P06.\n\nP06 Harden build agents\nFindings: C3, M7 (High). Owner: Steve Evans. 2027-02-01 to 2027-02-05. Service impact: Low. Change request: Yes.\nHow: Remove the /run/containerd/containerd.sock mount; build with rootless BuildKit or kaniko; replace jabbermouth/ads-linux-agent with a CABI-owned image; restrict the kaniko pod-runner role to build-agents.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "P06"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 2.5,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "P07",
   "w": null,
   "title": "On-prem K8s: NetworkPolicies for longhorn-system and the ingress namespace (P07)",
   "start": "2027-01-25",
   "due": "2027-01-27",
   "assign": "M.Sharma@cabi.org",
   "priority": "High",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation P07.\n\nP07 NetworkPolicies for longhorn-system and the ingress namespace\nFindings: H5 (High). Owner: Manu Sharma. 2027-01-25 to 2027-01-27. Service impact: Low. Change request: Yes.\nHow: Longhorn API only from Longhorn components and the ingress; ingress webhook only from the API server.\nNotes: Longhorn API currently answers any pod with no login.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "P07"
   ],
   "owner": "Manu Sharma",
   "support": "",
   "effort": 1.5,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "P08",
   "w": null,
   "title": "On-prem K8s: SSH hardening and host firewall on all nodes (P08)",
   "start": "2027-02-01",
   "due": "2027-02-05",
   "assign": "S.Steele@cabi.org",
   "priority": "High",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation P08.\n\nP08 SSH hardening and host firewall on all nodes\nFindings: H6, M6 (High). Owner: Shawn Steele. 2027-02-01 to 2027-02-05. Service impact: Low. Change request: Yes.\nHow: PasswordAuthentication no, PermitRootLogin no, X11Forwarding no (keys only); ufw/FortiGate rules: SSH and K8s ports from management and node ranges only.\nNotes: Test key access for every admin before turning off passwords.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "P08"
   ],
   "owner": "Shawn Steele",
   "support": "",
   "effort": 2.5,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "Q01",
   "w": null,
   "title": "On-prem K8s: upgrade cert-manager 1.8 to current (Q01)",
   "start": "2027-02-15",
   "due": "2027-02-19",
   "assign": "M.Sharma@cabi.org",
   "priority": "High",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation Q01.\n\nQ01 Upgrade cert-manager 1.8 to current\nFindings: H3 (High). Owner: Manu Sharma. 2027-02-15 to 2027-02-19. Service impact: Low. Change request: Yes.\nHow: Step through supported versions; check CRD upgrades and the ClusterIssuers.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "Q01"
   ],
   "owner": "Manu Sharma",
   "support": "",
   "effort": 2.5,
   "goal": "Goal 3: Modernise Infrastructure Platforms",
   "changeRequest": true
  },
  {
   "key": "Q02",
   "w": null,
   "title": "On-prem K8s: upgrade MetalLB 0.9.5 to current (Q02)",
   "start": "2027-02-22",
   "due": "2027-02-26",
   "assign": "s.evans@cabi.org",
   "priority": "High",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation Q02.\n\nQ02 Upgrade MetalLB 0.9.5 to current\nFindings: H3 (High). Owner: Steve Evans. 2027-02-22 to 2027-02-26. Service impact: Change window. Change request: Yes.\nHow: Move ConfigMap config to IPAddressPool / L2Advertisement CRDs; keep the same addresses (10.10.4.67, .71, .126).\nNotes: Risk: LoadBalancer IPs - plan a rollback.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "Q02"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 2.5,
   "goal": "Goal 3: Modernise Infrastructure Platforms",
   "changeRequest": true
  },
  {
   "key": "Q03",
   "w": null,
   "title": "On-prem K8s: upgrade Longhorn 1.6.4 to a supported release (Q03)",
   "start": "2027-03-01",
   "due": "2027-03-12",
   "assign": "S.Steele@cabi.org",
   "priority": "High",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation Q03.\n\nQ03 Upgrade Longhorn 1.6.4 to a supported release\nFindings: H3 (High). Owner: Shawn Steele. 2027-03-01 to 2027-03-12. Service impact: Change window. Change request: Yes.\nHow: One minor version at a time; healthy volumes and a SAN snapshot before each step.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "Q03"
   ],
   "owner": "Shawn Steele",
   "support": "",
   "effort": 5.0,
   "goal": "Goal 3: Modernise Infrastructure Platforms",
   "changeRequest": true
  },
  {
   "key": "K8S-Q05",
   "w": null,
   "title": "On-prem K8s: control-plane, kubelet and TLS hardening (Q05, Q06)",
   "start": "2027-03-15",
   "due": "2027-03-17",
   "assign": "s.evans@cabi.org;M.Sharma@cabi.org",
   "priority": "Medium",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation Q05, Q06.\n\nQ05 Control-plane and kubelet hardening\nFindings: M6, L3 (Medium). Owner: Steve Evans. 2027-03-15 to 2027-03-17. Service impact: Change window. Change request: Yes.\nHow: --profiling=false; kubelet seccompDefault true, PID limits, config.yaml 600; firewall metrics ports (2381, 10249, 10257, 10259).\n\nQ06 TLS hardening and certificate hygiene\nFindings: X2 (Medium). Owner: Manu Sharma. 2027-03-15 to 2027-03-17. Service impact: Change window. Change request: Yes.\nHow: API server --tls-min-version=VersionTLS12 and --tls-cipher-suites; kubelet tlsCipherSuites (CIS 1.2.29, 4.2.12). Delete the 14 dead cert-manager Certificates and old CertificateRequests; set revisionHistoryLimit 3. Grafana alert at 21 days before any certificate expires.\nNotes: Earlier audit: TLS and certificate weaknesses.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning). Tick the checklist as each item is done.",
   "checklist": [
    "Q05 Control-plane and kubelet hardening (Steve)",
    "Q06 TLS hardening and certificate hygiene (Manu)"
   ],
   "ids": [
    "Q05",
    "Q06"
   ],
   "owner": "Steve Evans",
   "support": "Manu Sharma",
   "effort": 3.0,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "A02",
   "w": null,
   "title": "AKS: implement NetworkPolicies (A02)",
   "start": "2027-03-01",
   "due": "2027-03-12",
   "assign": "s.evans@cabi.org",
   "priority": "High",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation A02.\n\nA02 Implement NetworkPolicies on AKS\nFindings: X6, H5 (High). Owner: Steve Evans. 2027-03-01 to 2027-03-12. Service impact: Change window. Change request: Yes.\nHow: Check the cluster's network policy engine (Azure, Calico or Cilium) - enabling one may need a node pool change. Then default-deny per namespace with allow rules.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "A02"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 5.0,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "K8S-P23",
   "w": null,
   "title": "On-prem K8s security: Phases 2-3 checks, clean-up and planning (no change needed)",
   "start": "2027-02-22",
   "due": "2027-04-23",
   "assign": "K.Duffy@cabi.org;M.Sharma@cabi.org;S.Steele@cabi.org",
   "priority": "Medium",
   "labels": "Platforms & DevOps",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation Q07, R02, R03, R05.\n\nQ07 Check authentication on internal tools\nFindings: X4 (Medium). Owner: Kieran Duffy. 2027-02-22 to 2027-02-26. Service impact: None. Change request: No.\nHow: Grafana, RabbitMQ (dev/staging), Seq, Longhorn: no default or shared admin passwords; Entra ID SSO where supported (Grafana, Seq); rotate shared passwords into RDM.\nNotes: Earlier audit: weak authentication mechanisms.\n\nR02 CABI-owned container registry and image scanning\nFindings: M7 (Medium). Owner: Developers. 2027-03-22 to 2027-04-06. Service impact: None. Change request: No.\nHow: Move CABI images to ACR; Trivy scan in pipelines; later enforce allowed registries (Kyverno).\nNotes: 588 of ~700 containers pull from Docker Hub.\n\nR03 Remove Rancher/Fleet leftovers, unused namespaces and old DaemonSets\nFindings: L1, L2, L5, L7, M4 (Low). Owner: Manu Sharma. 2027-04-05 to 2027-04-07. Service impact: None. Change request: No.\nHow: cattle-system, fleet-system, cattle-prometheus, datadog, prometheus-monitoring, test/sandbox namespaces (confirm first), Windows flannel/kube-proxy, Longhorn installer DaemonSets. Pin kubectl on master-01 to the server version.\n\nR05 Plan the Ubuntu 22.04 to 24.04 node move\nFindings: L6 (Low). Owner: Shawn Steele. 2027-04-19 to 2027-04-23. Service impact: None. Change request: No.\nHow: 22.04 standard support ends 2027; combine with the node/VM refresh.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning). Tick the checklist as each item is done.",
   "checklist": [
    "Q07 Check authentication on internal tools (Kieran)",
    "R02 CABI-owned container registry and image scanning (Developers)",
    "R03 Remove Rancher/Fleet leftovers, unused namespaces and old DaemonSets (Manu)",
    "R05 Plan the Ubuntu 22.04 to 24.04 node move (Shawn)"
   ],
   "ids": [
    "Q07",
    "R02",
    "R03",
    "R05"
   ],
   "owner": "Kieran Duffy",
   "support": "Developers; Manu Sharma; Shawn Steele",
   "effort": 11.5,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": false
  },
  {
   "key": "R04",
   "w": null,
   "title": "On-prem K8s: kubelet serving-certificate bootstrap (R04)",
   "start": "2027-04-12",
   "due": "2027-04-14",
   "assign": "s.evans@cabi.org",
   "priority": "Low",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation R04.\n\nR04 Kubelet serving-certificate bootstrap\nFindings: L4 (Low). Owner: Steve Evans. 2027-04-12 to 2027-04-14. Service impact: Change window. Change request: Yes.\nHow: serverTLSBootstrap true; approve kubelet serving CSRs; add --kubelet-certificate-authority to the API server.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "R04"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 1.5,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "R07",
   "w": null,
   "title": "On-prem K8s: Entra ID sign-in for kubectl, retire client-certificate users (R07)",
   "start": "2027-04-19",
   "due": "2027-04-30",
   "assign": "s.evans@cabi.org",
   "priority": "High",
   "labels": "Platforms & DevOps;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation R07.\n\nR07 Entra ID sign-in for kubectl; retire client-certificate users\nFindings: X3, H1 (High). Owner: Steve Evans. 2027-04-19 to 2027-04-30. Service impact: Change window. Change request: Yes.\nHow: Structured authentication config (OIDC) on the API server; kubelogin on admin PCs; map Entra ID groups to roles from the RBAC register; then delete the *-admin certificate users' bindings. Keep admin.conf as break-glass in RDM.\nNotes: Earlier audit: weak authentication mechanisms. Client certificates can't be revoked.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "R07"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 5.0,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  }
 ],
 "reuse": [
  {
   "key": "U10",
   "w": "W010",
   "title": null,
   "start": "2026-12-07",
   "due": "2026-12-07",
   "assign": "s.evans@cabi.org",
   "priority": "Medium",
   "labels": "Hard deadline",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation U10.\n\nU10 Renew the admin kubeconfig client certificate (expires 28 Jan 2027)\nFindings: L6 (Medium). Owner: Steve Evans. 2026-12-07 to 2026-12-07. Service impact: None. Change request: No.\nHow: kubeadm certs renew admin.conf on master-01; copy to ~its/.kube/config; check scripts still work.\nNotes: Hard deadline 28 Jan 2027; health scripts and cron jobs stop if it lapses.\n\nThe admin kubeconfig certificate expires 28 Jan 2027, so this is now due in December, not April.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "U10"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 0.5,
   "goal": "Goal 1: Improve Infrastructure Availability and Resilience",
   "changeRequest": false
  },
  {
   "key": "U12",
   "w": "W187",
   "title": null,
   "start": "2026-11-23",
   "due": "2026-11-27",
   "assign": "s.evans@cabi.org",
   "priority": "Medium",
   "labels": "",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation U12.\n\nU12 Decide Let's Encrypt validation for the F5 ingress\nFindings: H4 (Medium). Owner: Steve Evans. 2026-11-23 to 2026-11-27. Service impact: None. Change request: No.\nHow: Port 80 permanently open to the ingress (redirect to HTTPS) or cert-manager DNS-01 (needs DNS API access). Renewals start ~2 Jan; certs expire 1 Feb 2027.\nNotes: Must be settled before the F5 cutover goes live.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "U12"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 2.5,
   "goal": "Goal 1: Improve Infrastructure Availability and Resilience",
   "changeRequest": false,
   "undefer": true
  },
  {
   "key": "F01",
   "w": "W283",
   "title": "On-prem K8s: F5 NGINX ingress migration and removal of the old ingress-nginx (F01-F03, AppDS)",
   "start": "2026-11-11",
   "due": "2026-12-16",
   "assign": "S.Steele@cabi.org",
   "priority": "Urgent",
   "labels": "Platforms & DevOps;AppDS;Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation F01, F02, F03.\n\nF01 F5 NGINX migration - replace the 65 snippet annotations\nFindings: C1 (Critical). Owner: AppsDS. 2026-11-11 to 2026-12-08. Service impact: Change window. Change request: Yes.\nHow: Map each configuration-snippet to supported F5 NGINX config; do not enable snippets on the new controller.\nNotes: Dates assumed - update with the AppsDS plan.\n\nF02 F5 NGINX migration - carry IP allow-lists and TLS to all 192 ingresses\nFindings: H4 (High). Owner: AppsDS. 2026-11-23 to 2026-12-11. Service impact: Change window. Change request: Yes.\nHow: Internal hosts get CABI-only allow-lists (U04); consider a separate internal-only ingress class.\nNotes: Dates assumed.\n\nF03 Decommission the old ingress-nginx completely\nFindings: C1 (Critical). Owner: AppsDS. 2026-12-14 to 2026-12-16. Service impact: Low. Change request: Yes.\nHow: After cutover: delete controller, admission webhook, ClusterRoles/bindings, ConfigMap and namespace; release 10.10.4.67 or move it to F5.\nNotes: Old controller must not keep running in parallel.\n\nAppDS deliver this; dates are assumptions, update them from the AppDS plan. Closes C1 only once the old ingress-nginx is fully removed (F03).\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning). Tick the checklist as each item is done.",
   "checklist": [
    "F01 F5 NGINX migration - replace the 65 snippet annotations (AppsDS)",
    "F02 F5 NGINX migration - carry IP allow-lists and TLS to all 192 ingresses (AppsDS)",
    "F03 Decommission the old ingress-nginx completely (AppsDS)"
   ],
   "ids": [
    "F01",
    "F02",
    "F03"
   ],
   "owner": "Shawn Steele",
   "support": "AppsDS",
   "effort": 19.0,
   "goal": "Goal 3: Modernise Infrastructure Platforms",
   "changeRequest": true,
   "createIfMissing": true,
   "undefer": true
  },
  {
   "key": "P01",
   "w": "W378",
   "title": null,
   "start": "2027-01-18",
   "due": "2027-01-19",
   "assign": "s.evans@cabi.org",
   "priority": "Medium",
   "labels": "Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation P01.\n\nP01 Turn on Secret encryption at rest\nFindings: M1 (Medium). Owner: Steve Evans. 2027-01-18 to 2027-01-19. Service impact: Change window. Change request: Yes.\nHow: Follow encryption-at-rest-steps.md (secretbox) on all 3 masters; add to kubeadm-config; rewrite all Secrets; key in RDM. Delete pre-change etcd snapshots once new ones exist.\nNotes: Do before the 1.35 upgrade so kubeadm keeps the flag.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "P01"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 1.0,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true,
   "keepDates": true
  },
  {
   "key": "P03",
   "w": "W276",
   "title": null,
   "start": "2027-01-25",
   "due": "2027-02-12",
   "assign": "s.evans@cabi.org",
   "priority": "High",
   "labels": "Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation P03, P04.\n\nP03 Upgrade Kubernetes 1.34 to 1.35\nFindings: H2 (High). Owner: Steve Evans. 2027-01-25 to 2027-01-29. Service impact: Change window. Change request: Yes.\nHow: Manual etcd backup + SAN snapshot first. Check Calico, Longhorn and MetalLB compatibility. kubeadm upgrade masters then workers, one at a time.\nNotes: 1.35 itself is only supported to 28 Feb 2027 - P04 follows straight on. Consider consultant help.\n\nP04 Upgrade Kubernetes 1.35 to 1.36\nFindings: H2 (High). Owner: Steve Evans. 2027-02-08 to 2027-02-12. Service impact: Change window. Change request: Yes.\nHow: Same process as P03. Confirm 1.36 end-of-support date on kubernetes.io/releases.\nNotes: Must be done before 28 Feb 2027.\n\n1.35 is only supported until 28 Feb 2027, so do 1.34 > 1.35 > 1.36 back to back. Raise a second change for 1.36 with W276 at the start of its subject.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning). Tick the checklist as each item is done.",
   "checklist": [
    "P03 Upgrade Kubernetes 1.34 to 1.35 (Steve)",
    "P04 Upgrade Kubernetes 1.35 to 1.36 (Steve)"
   ],
   "ids": [
    "P03",
    "P04"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 5.0,
   "goal": "Goal 3: Modernise Infrastructure Platforms",
   "changeRequest": true
  },
  {
   "key": "P09",
   "w": "W311",
   "title": "Kubernetes RBAC access register and review process (P09)",
   "start": "2027-01-18",
   "due": "2027-01-22",
   "assign": "J.Brown@cabi.org;K.Duffy@cabi.org",
   "priority": "Medium",
   "labels": "Security",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation P09.\n\nP09 Write the RBAC access register and review process\nFindings: X1, H1 (Medium). Owner: Jamie Brown. 2027-01-18 to 2027-01-22. Service impact: None. Change request: No.\nHow: Who gets cluster-admin / namespace admin / deploy / read-only, and why; quarterly access review; leaver steps (delete bindings, rotate shared creds). Store in the Kubernetes project.\nNotes: Earlier audit: review and document excessive privileges.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "P09"
   ],
   "owner": "Jamie Brown",
   "support": "",
   "effort": 2.5,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": false,
   "createIfMissing": true,
   "undefer": true
  },
  {
   "key": "A01",
   "w": "W308",
   "title": null,
   "start": "2027-02-01",
   "due": "2027-02-03",
   "assign": "s.evans@cabi.org",
   "priority": "High",
   "labels": "",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation A01.\n\nA01 Run the security audit against AKS\nFindings: X6 (High). Owner: Steve Evans. 2027-02-01 to 2027-02-03. Service impact: None. Change request: No.\nHow: Adapt k8s-security-audit.sh for AKS (skip host and control-plane checks; add az aks show for network policy, RBAC, authorised IP ranges). Record findings in the AKS project.\nNotes: Earlier audit asked for Network Policies on AKS too.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "A01"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 1.5,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": false,
   "keepDates": true
  },
  {
   "key": "Q04",
   "w": "W312",
   "title": null,
   "start": "2027-02-15",
   "due": "2027-03-05",
   "assign": "",
   "priority": "Medium",
   "labels": "Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation Q04.\n\nQ04 Pod Security Admission and LimitRanges on app namespaces\nFindings: M3 (Medium). Owner: Developers. 2027-02-15 to 2027-03-05. Service impact: Low. Change request: Yes.\nHow: Label enforce=baseline + warn=restricted, warn-only for 2 weeks first; LimitRanges; automountServiceAccountToken false in chart defaults.\nNotes: 623 of 668 pods may run as root; 622 have no limits.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "Q04"
   ],
   "owner": "Steve Evans",
   "support": "Developers",
   "effort": 7.5,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "R01",
   "w": "W318",
   "title": null,
   "start": "2027-03-15",
   "due": "2027-04-06",
   "assign": "M.Sharma@cabi.org",
   "priority": "High",
   "labels": "Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation R01.\n\nR01 Default-deny NetworkPolicies per app namespace\nFindings: H5 (High). Owner: Manu Sharma. 2027-03-15 to 2027-04-06. Service impact: Low. Change request: Yes.\nHow: Default deny ingress, then allow from the ingress controller and within each app; development, staging, production first, sandboxes last.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "R01"
   ],
   "owner": "Manu Sharma",
   "support": "",
   "effort": 7.5,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true
  },
  {
   "key": "R08",
   "w": "W313",
   "title": null,
   "start": "2027-04-06",
   "due": "2027-04-19",
   "assign": "M.Sharma@cabi.org",
   "priority": "Medium",
   "labels": "Change request",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation R08.\n\nR08 Kyverno policies for images and pod security\nFindings: X5, M7, M3 (Medium). Owner: Manu Sharma. 2027-04-06 to 2027-04-19. Service impact: Low. Change request: Yes.\nHow: Install Kyverno in audit mode: allowed registries, no :latest, Pod Security Standards. Review reports for 2 weeks, then enforce in development/staging/production.\nNotes: Earlier audit: missing image security controls.\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "R08"
   ],
   "owner": "Manu Sharma",
   "support": "",
   "effort": 5.0,
   "goal": "Goal 2: Strengthen Cyber Security and Compliance",
   "changeRequest": true,
   "keepDates": true
  },
  {
   "key": "R06",
   "w": "W317",
   "title": null,
   "start": "2027-05-04",
   "due": "2027-05-04",
   "assign": "s.evans@cabi.org",
   "priority": "Medium",
   "labels": "",
   "description": "On-prem Kubernetes security audit, 10 Nov 2026: remediation R06.\n\nR06 Rerun the security audit and report to the CIO\nFindings: All (Medium). Owner: Steve Evans. 2027-05-04 to 2027-05-04. Service impact: None. Change request: No.\nHow: After R07. bash ~/k8s-security-audit.sh; compare CIS/NSA/MITRE scores with Nov 2026; update the report.\nNotes: Also worth a quick rerun after Phase 1 (mid-Feb).\n\nTracked in K8s-Security-Remediation-Plan.xlsx (Team Planning).",
   "checklist": [],
   "ids": [
    "R06"
   ],
   "owner": "Steve Evans",
   "support": "",
   "effort": 0.5,
   "goal": "Goal 5: Develop Team Capability and Strategic Planning",
   "changeRequest": false
  }
 ]
}
'@
$spec = $specJson | ConvertFrom-Json -AsHashtable
$Source = 'Planner'   # must be a value from the Lists tab
$Workstream = 'Platforms and DevOps'
$Priority = @{ Urgent = 1; High = 3; Medium = 5; Low = 9 }
$Names = @{ 's.evans@cabi.org' = 'Steve Evans'; 'j.brown@cabi.org' = 'Jamie Brown'; 'k.duffy@cabi.org' = 'Kieran Duffy'; 's.steele@cabi.org' = 'Shawn Steele'; 'm.sharma@cabi.org' = 'Manu Sharma' }

# ---------------------------------------------------------------- Graph helpers
function Invoke-Graph([string] $Method = 'GET', [string] $Uri, $Body, [string] $ETag) {
    $h = @{}; if ($ETag) { $h['If-Match'] = $ETag }; if ($Method -ne 'GET') { $h['Prefer'] = 'return=representation' }
    for ($i = 1; $i -le 5; $i++) {
        try {
            $req = @{ Method = $Method; Uri = $Uri; Headers = $h; OutputType = 'Hashtable' }
            if ($null -ne $Body) { $req.Body = ($Body | ConvertTo-Json -Depth 8 -Compress); $req.ContentType = 'application/json' }
            return Invoke-MgGraphRequest @req
        } catch {
            if ($_.Exception.Response.StatusCode.value__ -in 409, 412, 429, 503, 504 -and $i -lt 5) { Start-Sleep -Seconds (3 * $i); continue }
            throw
        }
    }
}
function Get-AllPages([string] $Uri) {
    $items = @(); while ($Uri) { $p = Invoke-Graph -Uri $Uri; $items += $p.value; $Uri = $p.'@odata.nextLink' }; return $items
}
function PDate([string] $d) { "$($d)T12:00:00Z" }   # midday UTC, so the date is the same in the UK and India
$users = @{}
function Get-UserId([string] $e) {
    $e = $e.Trim().ToLower()
    if (-not $users.ContainsKey($e)) { try { $users[$e] = (Invoke-Graph -Uri "v1.0/users/$e`?`$select=id").id } catch { Write-Warning "No user $e"; $users[$e] = $null } }
    $users[$e]
}
function Get-NewAssignments([string] $list, $existing) {
    $a = @{}
    foreach ($e in ($list -split ';' | Where-Object { $_ })) {
        $id = Get-UserId $e
        if ($id -and -not ($existing -and $existing.ContainsKey($id))) { $a[$id] = @{ '@odata.type' = '#microsoft.graph.plannerAssignment'; orderHint = ' !' } }
    }
    $a
}
function Get-NewLabels([string] $list) {
    $c = @{}
    foreach ($n in ($list -split ';' | Where-Object { $_ })) {
        $k = $labelMap[$n.Trim().ToLower()]
        if ($k) { $c[$k] = $true } else { Write-Warning "Label '$n' isn't in the plan; skipped." }
    }
    $c
}
function Set-Details([string] $taskId, [string] $note, [string[]] $checklist, [switch] $Append) {
    $d = Invoke-Graph -Uri "v1.0/planner/tasks/$taskId/details"
    $body = @{}
    $old = "$($d.description)"
    if ($note -and $old -notmatch [regex]::Escape(($note -split "`n")[0])) {
        $body.description = if ($Append -and $old.Trim()) { $old.TrimEnd() + "`n`n" + $note } else { $note }
    }
    $have = @($d.checklist.Values | ForEach-Object { $_.title })
    $add = @($checklist | Where-Object { $_ -and $_ -notin $have })
    if ($add) {
        if ($have.Count + $add.Count -gt 20) { Write-Warning "Planner allows 20 checklist items; only some were added to $taskId."; $add = $add[0..([Math]::Max(0, 19 - $have.Count))] }
        $body.checklist = @{}
        foreach ($t in $add) { $body.checklist[[guid]::NewGuid().ToString()] = @{ '@odata.type' = 'microsoft.graph.plannerChecklistItem'; title = $t; isChecked = $false } }
        $body.previewType = 'checklist'
    }
    if ($body.Count) { $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$taskId/details" -ETag $d.'@odata.etag' -Body $body }
}
function Set-TaskDates([string] $taskId, [string] $start, [string] $due) {
    # Planner refuses a start after the current due date (and the reverse), so send them in a safe order.
    $t = Invoke-Graph -Uri "v1.0/planner/tasks/$taskId"
    $curStart = if ($t.startDateTime) { ([datetime]$t.startDateTime).ToString('yyyy-MM-dd') } else { '' }
    $order = if ($curStart -and $due -lt $curStart) { 'startDateTime', 'dueDateTime' } else { 'dueDateTime', 'startDateTime' }
    foreach ($f in $order) {
        $t = Invoke-Graph -Uri "v1.0/planner/tasks/$taskId"
        $v = if ($f -eq 'startDateTime') { PDate $start } else { PDate $due }
        $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$taskId" -ETag $t.'@odata.etag' -Body @{ $f = $v }
    }
}
function Get-Bucket([string] $start, [string] $due) {
    $s = [datetime]$start; $today = (Get-Date).Date
    $name = if ($s -le $today.AddDays(7)) { 'In progress' } elseif ($s -le $today.AddMonths(1)) { 'This month' } elseif ($s -le $today.AddMonths(3)) { 'Next 3 months' } else { 'Later' }
    if ($buckets.ContainsKey($name)) { $buckets[$name] } else { $buckets.Values | Select-Object -First 1 }
}

# ---------------------------------------------------------------- Planner
Import-Module Microsoft.Graph.Authentication
Connect-MgGraph -Scopes 'Tasks.ReadWrite', 'Group.Read.All', 'User.ReadBasic.All' -NoWelcome
$plan = Invoke-Graph -Uri "v1.0/planner/plans/$PlanId"; Write-Host "Plan: $($plan.title)"
$buckets = @{}; foreach ($b in (Get-AllPages "v1.0/planner/plans/$PlanId/buckets")) { $buckets[$b.name] = $b.id }
$cats = (Invoke-Graph -Uri "v1.0/planner/plans/$PlanId/details").categoryDescriptions
$labelMap = @{}; foreach ($k in $cats.Keys) { if ($cats[$k]) { $labelMap[$cats[$k].Trim().ToLower()] = $k } }
$tasks = @(Get-AllPages "v1.0/planner/plans/$PlanId/tasks")
$byW = @{}; foreach ($t in $tasks) { if ($t.title -match '^(W\d{3,4})\b') { $byW[$Matches[1]] = $t } }

$used = @($byW.Keys | ForEach-Object { [int]$_.Substring(1) })
$wbIds = @()
if (Test-Path -LiteralPath $Path) {
    Import-Module ImportExcel
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("wp-" + [guid]::NewGuid().ToString('N') + '.xlsx')
    Copy-Item -LiteralPath $Path $tmp -WhatIf:$false
    try { $wbIds = @(Import-Excel -Path $tmp -WorksheetName 'Work plan' -StartRow 4 | ForEach-Object { "$($_.ID)" } | Where-Object { $_ -match '^W\d{3,4}$' }) }
    finally { Remove-Item $tmp -WhatIf:$false -ErrorAction SilentlyContinue }
    $used += @($wbIds | ForEach-Object { [int]$_.Substring(1) })
} elseif (-not $SkipWorkbook) { throw "Workbook not found: $Path (use -Path, or -SkipWorkbook for Planner only)" }
$next = [int](($used | Measure-Object -Maximum).Maximum) + 1

$results = @()
Write-Host "`nNew tasks" -ForegroundColor Cyan
foreach ($s in $spec.new) {
    $found = $tasks | Where-Object { ($_.title -replace '^W\d{3,4}\s+', '').Trim() -eq $s.title } | Select-Object -First 1
    if ($found) {
        $w = ($found.title -split ' ')[0]
        Write-Host "  Already in Planner: $($found.title)"
        $results += [pscustomobject]@{ Key = $s.key; ID = $w; Title = $s.title; PlannerTaskId = $found.id; Action = 'exists'; Spec = $s }
        continue
    }
    if ($WorkbookOnly) { Write-Warning "  Not in Planner yet: $($s.title); run without -WorkbookOnly first."; continue }
    $w = 'W' + $next.ToString('000'); $next++
    $title = "$w $($s.title)"
    if ($PSCmdlet.ShouldProcess($title, "Create Planner task ($($s.start) to $($s.due), $($s.labels))")) {
        $body = @{
            planId = $PlanId; bucketId = (Get-Bucket $s.start $s.due); title = $title
            assignments = (Get-NewAssignments $s.assign $null); appliedCategories = (Get-NewLabels $s.labels)
            startDateTime = (PDate $s.start); dueDateTime = (PDate $s.due); priority = $Priority[$s.priority]
        }
        $t = Invoke-Graph -Method POST -Uri 'v1.0/planner/tasks' -Body $body
        Start-Sleep -Milliseconds 500
        Set-Details $t.id $s.description $s.checklist
        Write-Host "  Created $title"
        $results += [pscustomobject]@{ Key = $s.key; ID = $w; Title = $s.title; PlannerTaskId = $t.id; Action = 'created'; Spec = $s }
    } else {
        $results += [pscustomobject]@{ Key = $s.key; ID = $w; Title = $s.title; PlannerTaskId = ''; Action = 'would create'; Spec = $s }
    }
}

Write-Host "`nExisting tasks" -ForegroundColor Cyan
foreach ($s in $spec.reuse) {
    $t = $byW[$s.w]
    $note = "On-prem K8s security audit, 10 Nov 2026: this task now covers $($s.ids -join ', ')." + ($s.description -replace '^[^\n]*\n', "`n")
    if ($WorkbookOnly) {
        if (-not $t) { Write-Warning "  $($s.w) isn't in Planner yet; run without -WorkbookOnly first."; continue }
        $results += [pscustomobject]@{ Key = $s.w; ID = $s.w; Title = $t.title; PlannerTaskId = $t.id; Action = 'found'; Spec = $s }
        continue
    }
    if (-not $t) {
        if (-not $s.createIfMissing) { Write-Warning "  $($s.w) isn't in Planner; skipped."; continue }
        $title = "$($s.w) $($s.title)"
        if ($PSCmdlet.ShouldProcess($title, "Create Planner task (was deferred) ($($s.start) to $($s.due))")) {
            $body = @{
                planId = $PlanId; bucketId = (Get-Bucket $s.start $s.due); title = $title
                assignments = (Get-NewAssignments $s.assign $null); appliedCategories = (Get-NewLabels $s.labels)
                startDateTime = (PDate $s.start); dueDateTime = (PDate $s.due); priority = $Priority[$s.priority]
            }
            $t = Invoke-Graph -Method POST -Uri 'v1.0/planner/tasks' -Body $body
            Start-Sleep -Milliseconds 500
            Set-Details $t.id $note $s.checklist
            Write-Host "  Created $title"
        }
        $results += [pscustomobject]@{ Key = $s.w; ID = $s.w; Title = $s.title; PlannerTaskId = "$($t.id)"; Action = $(if ($WhatIfPreference) { 'would create (was deferred)' } else { 'created (was deferred)' }); Spec = $s }
        continue
    }
    $what = @()
    if (-not $s.keepDates) { $what += "dates $($s.start) to $($s.due)" }
    if ($s.labels) { $what += "labels +$($s.labels)" }
    if ($s.assign) { $what += "owners +$($s.assign)" }
    $what += 'note'; if ($s.checklist) { $what += "checklist $($s.ids -join ', ')" }
    if ($PSCmdlet.ShouldProcess($t.title, "Update: $($what -join '; ')")) {
        if (-not $s.keepDates) { Set-TaskDates $t.id $s.start $s.due }
        $cur = Invoke-Graph -Uri "v1.0/planner/tasks/$($t.id)"
        $patch = @{}
        $asg = Get-NewAssignments $s.assign $cur.assignments; if ($asg.Count) { $patch.assignments = $asg }
        $lab = Get-NewLabels $s.labels; if ($lab.Count) { $patch.appliedCategories = $lab }
        if ($Priority[$s.priority] -lt $cur.priority) { $patch.priority = $Priority[$s.priority] }   # only raise priority
        if ($patch.Count) { $null = Invoke-Graph -Method PATCH -Uri "v1.0/planner/tasks/$($t.id)" -ETag $cur.'@odata.etag' -Body $patch }
        Set-Details $t.id $note $s.checklist -Append
        Write-Host "  Updated $($t.title.Substring(0, [Math]::Min(70, $t.title.Length)))"
    }
    $results += [pscustomobject]@{ Key = $s.w; ID = $s.w; Title = $t.title; PlannerTaskId = $t.id; Action = $(if ($WhatIfPreference) { 'would update' } else { 'updated' }); Spec = $s }
}
$csv = Join-Path $OutFolder 'k8s-remediation-planner.csv'
$results | Select-Object Key, ID, Title, PlannerTaskId, Action, @{ n = 'Start'; e = { $_.Spec.start } }, @{ n = 'Due'; e = { $_.Spec.due } }, @{ n = 'Covers'; e = { $_.Spec.ids -join ' ' } } |
    Export-Csv $csv -NoTypeInformation -Encoding UTF8 -WhatIf:$false
Write-Host "`nSaved $csv"

# ---------------------------------------------------------------- Workbook (Excel desktop)
if ($SkipWorkbook) { Write-Host 'Workbook skipped (-SkipWorkbook).'; return }
if ($WhatIfPreference) { Write-Host "What if: would add $(@($results | Where-Object { $_.Spec.w -eq $null -and $_.ID -notin $wbIds }).Count) row(s) to 'Work plan' and update $(@($spec.reuse).Count) row(s)."; return }

$xl = New-Object -ComObject Excel.Application
$xl.Visible = $false; $xl.DisplayAlerts = $false
try {
    $wb = $xl.Workbooks.Open($Path)
    if ($wb.ReadOnly) { throw 'The workbook opened read-only: close it in Excel (here and on other PCs) and run again.' }
    function Invoke-Xl([scriptblock] $Block) {
        # Excel sometimes answers "busy" (RPC_E_CALL_REJECTED) while it recalculates: wait and try again.
        for ($i = 1; $i -le 20; $i++) {
            try { return (& $Block) }
            catch { if ("$_" -match '0x80010001|0x8001010A|RPC_E_CALL_REJECTED|RPC_E_SERVERCALL_RETRYLATER' -and $i -lt 20) { Start-Sleep -Milliseconds (300 * $i) } else { throw } }
        }
    }
    $xl.ScreenUpdating = $false; $xl.EnableEvents = $false
    $xl.Calculation = -4135   # manual while rows go in; recalculated before saving
    $ws = $wb.Worksheets.Item('Work plan'); $ps = $wb.Worksheets.Item('Planner sync')
    $col = @{}; for ($c = 1; $c -le 60; $c++) { $h = "$($ws.Cells.Item(4, $c).Value2)"; if ($h -and -not $col.ContainsKey($h)) { $col[$h] = $c } }
    foreach ($h in 'ID', 'Workstream', 'Task', 'Source', 'Owner', 'Support', 'Effort (days)', 'Priority', 'Planner due', 'Depends on', 'Notes', 'Team goal', 'Status (manual)', 'Planned start', 'Planned due', 'Planner row', 'Tooling cost', 'Cost detail') {
        if (-not $col.ContainsKey($h)) { throw "Column '$h' not found on row 4 of 'Work plan'." }
    }
    $wp = $ws.ListObjects.Item('WorkPlan'); $pst = $ps.ListObjects.Item('PlannerSync')
    function Add-SheetRow($sheet, $table, [int] $row) {
        $top = $table.Range.Row
        if ($row -le $top + 1 -or $row -gt $top + $table.ListRows.Count) { throw "Row $row is outside table $($table.Name)." }
        try {
            # Filters block inserts, so show all rows first.
            if ($table.ShowAutoFilter -and $table.AutoFilter.FilterMode) { $table.AutoFilter.ShowAllData() }
            if ($sheet.FilterMode) { $sheet.ShowAllData() }
            $sheet.Application.CutCopyMode = 0
            # Insert a whole sheet row inside the table: the table and every range that ends at its last row grow by one.
            $null = Invoke-Xl { $sheet.Rows.Item($row).EntireRow.Insert(-4121) }
            # Copy the row above over it: formulas, formats, lists and the month bars.
            $null = Invoke-Xl { $sheet.Rows.Item($row - 1).Copy($sheet.Rows.Item($row)) }
        } catch { throw "Couldn't add row $row on '$($sheet.Name)': $($_.Exception.Message)" }
    }
    function Set-DateCell($cell, $iso) {
        $d = if ($iso -is [datetime]) { $iso.Date } else { [datetime]::ParseExact("$iso".Substring(0, 10), 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) }
        try { $cell.Value2 = [double]$d.ToOADate() }
        catch { $cell.Formula = "=DATE($($d.Year),$($d.Month),$($d.Day))" }   # some Excel builds refuse a number here
    }
    $wpOffset = 3   # 'Planner sync' row n holds 'Work plan' row n+3
    $check = "$($ps.Cells.Item(2, 1).Formula)"
    if ($check -notmatch "'Work plan'!A5$") { throw "'Planner sync'!A2 isn't ='Work plan'!A5 ($check); the layout has changed, so the workbook wasn't touched." }
    function Find-Row([string] $id) {
        $vals = $ws.Range('A5:A2000').Value2
        for ($i = 1; $i -le 1996; $i++) { if ("$($vals[$i, 1])".Trim() -eq $id) { return $i + 4 } }
        0
    }
    $last = 4; $r = 5
    while ("$($ws.Cells.Item($r, 1).Value2)") { if ("$($ws.Cells.Item($r, $col.Workstream).Value2)" -eq $Workstream) { $last = $r }; $r++ }
    if ($last -lt 5) { throw "No '$Workstream' rows found." }

    $added = 0
    foreach ($x in ($results | Where-Object { $null -eq $_.Spec.w })) {
        if ((Find-Row $x.ID) -gt 0) { Write-Host "  Row already there: $($x.ID)"; continue }
        $s = $x.Spec; $new = $last + 1
        # Excel won't insert copied rows into a table, so add a table row, shift the cells to the right of
        # the table down to match, then copy the row above over it (formulas, formats, month bars).
        $psr = $new - $wpOffset
        Add-SheetRow $ws $wp $new
        Add-SheetRow $ps $pst $psr
        $set = @{ 'ID' = $x.ID; 'Workstream' = $Workstream; 'Task' = $s.title; 'Source' = $Source; 'Owner' = $s.owner; 'Support' = (($s.support -split '; ') | Where-Object { $_ -in $Names.Values }) -join '; '
            'Effort (days)' = $s.effort; 'Priority' = $s.priority; 'Planner due' = $null; 'Depends on' = $null
            'Notes' = "From the K8s security audit (10 Nov 2026), remediation $($s.ids -join ', ')." + $(if ($s.changeRequest) { ' Needs a change request.' } else { '' })
            'Team goal' = $s.goal; 'Status (manual)' = 'Not started'; 'Tooling cost' = 'None'; 'Cost detail' = $null }
        Invoke-Xl {
            foreach ($k in $set.Keys) { $v = $set[$k]; $cellK = $ws.Cells.Item($new, [int]$col[$k]); if ($null -eq $v) { $null = $cellK.ClearContents() } elseif ($v -is [double] -or $v -is [int] -or $v -is [long]) { $cellK.Value2 = [double]$v } else { $cellK.Value2 = [string]$v } }
        }
        Invoke-Xl { Set-DateCell $ws.Cells.Item($new, [int]$col['Planned start']) $s.start; Set-DateCell $ws.Cells.Item($new, [int]$col['Planned due']) $s.due }
        # Link to Planner by task ID first, then by W number (the copied formula pointed at the row above).
        Invoke-Xl {
            $ws.Cells.Item($new, $col['Planner row']).Formula = "=IF(COUNTIF('Import calc'!`$A`$2:`$A`$1000,""?*"")=0,"""",IFERROR(IF('Planner sync'!`$L`$$psr="""",NA(),MATCH('Planner sync'!`$L`$$psr,'Import calc'!`$F`$2:`$F`$1000,0)),IFERROR(MATCH(`$A$new&"" *"",'Import calc'!`$A`$2:`$A`$1000,0),"""")))"
            $ps.Cells.Item($psr, 12).NumberFormat = '@'; $ps.Cells.Item($psr, 12).Value2 = "$($x.PlannerTaskId)"; $ps.Cells.Item($psr, 13).Value2 = $null
        }
        $last = $new; $added++
        Write-Host "  Added row $new`: $($x.ID) $($s.title)"
    }
    foreach ($x in ($results | Where-Object { $_.Spec.w })) {
        $s = $x.Spec; $row = Find-Row $s.w
        if (-not $row) { Write-Warning "  $($s.w) isn't in 'Work plan'; skipped."; continue }
        $n = "K8s security audit 10 Nov 2026: covers $($s.ids -join ', ')."
        $cell = $ws.Cells.Item($row, $col.Notes); $old = "$($cell.Value2)"
        if ($old -notmatch [regex]::Escape($n)) { $cell.Value2 = ($(if ($old) { "$old. " } else { '' }) + $n) -replace '\.\. ', '. ' }
        if (-not $s.keepDates) {
            Set-DateCell $ws.Cells.Item($row, [int]$col['Planned start']) $s.start
            Set-DateCell $ws.Cells.Item($row, [int]$col['Planned due']) $s.due
        }
        if ($s.undefer -and "$($ws.Cells.Item($row, $col['Status (manual)']).Value2)" -eq 'Deferred') { $ws.Cells.Item($row, $col['Status (manual)']).Value2 = 'Not started' }
        if ($s.createIfMissing -and $x.PlannerTaskId) {
            $ws.Cells.Item($row, $col.Task).Value2 = $s.title
            $c = $ps.Cells.Item($row - $wpOffset, 12); $c.NumberFormat = '@'; $c.Value2 = "$($x.PlannerTaskId)"
        }
        Write-Host "  Updated row $row`: $($s.w)"
    }
    $xl.Calculation = -4105   # automatic again
    $xl.CalculateFull()
    $wb.Save()
    Write-Host "`nWorkbook saved: $added row(s) added, $(@($spec.reuse).Count) checked. Run a Pull and Refresh All as usual." -ForegroundColor Green
} catch {
    Write-Host "Stopped at line $($_.InvocationInfo.ScriptLineNumber): $("$($_.InvocationInfo.Line)".Trim())" -ForegroundColor Red
    Write-Host 'The workbook was NOT saved, so nothing in it has changed.' -ForegroundColor Yellow
    throw
} finally {
    if ($wb) { $wb.Close($false) }
    $xl.Quit()
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($xl)
}

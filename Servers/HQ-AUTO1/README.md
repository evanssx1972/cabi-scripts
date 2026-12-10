# HQ-AUTO1 - automation server build

**Purpose:** runs scheduled and pipeline-driven scripts from the `it-scripts` Azure DevOps repo
(AD health check, Veeam, server jobs, AKS/Azure jobs) via a self-hosted Azure Pipelines agent.

| Item | Value |
|---|---|
| Hardware | Physical server, previously named HQ-AP1 (never used) |
| OS | Windows Server 2022/2025, domain-joined |
| Agent | Azure Pipelines agent in pool **HQ-OnPrem**, org `https://dev.azure.com/CABIADS` |
| Runs as | gMSA **CABI_UK\gMSA-ADOAgent$** (password managed by AD) |
| Tools | `C:\Tools` (kubectl, kubelogin, helm - on PATH) |
| Output | `D:\ScriptOutput` (reports, logs) - C: is only 111 GB |
| Agent | `D:\agent` (work folder `D:\agent\_work`) |
| Tier | **Tier 0** if the gMSA is given admin rights on DCs - treat like a domain controller |

## Build steps

Do them in order. Every script is safe to re-run.

| # | Where | What | Changes things? |
|---|---|---|---|
| 0 | Azure DevOps | Create agent pool **HQ-OnPrem** (below) | Yes (ADO) |
| 1 | HQ-AP1 | `01-Test-ServerReadiness.ps1` - review the "Items to review" list, fix anything important | No - read-only |
| 2 | HQ-AP1 | `02-Rename-Server.ps1` - renames to HQ-AUTO1, restarts | Yes |
| 3 | HQ-AUTO1 | `03-Install-AutomationPrereqs.ps1` - tools, modules, hardening (20-40 min). Restart if told to | Yes |
| 4 | Your admin PC (Domain Admin) | `04-New-AgentServiceAccount.ps1` - creates `SG-AutomationAgents` + gMSA. **Then restart HQ-AUTO1** | Yes (AD) |
| 5 | HQ-AUTO1 | `05-Install-AdoAgent.ps1` - installs the agent as a service (needs a PAT, see below) | Yes |
| 6 | Azure DevOps | Run `pipelines/test-agent.yml` - all steps green | No |

Run the scripts in an **elevated Windows PowerShell** window. To get them onto the server before the repo is
cloned there, copy this folder to `C:\Build` on the server (e.g. `\\HQ-AP1\c$\Build`), then run
`Unblock-File C:\Build\*.ps1`.

### Step 0 - agent pool (Azure DevOps)

1. `https://dev.azure.com/CABIADS` > **Organization settings** > **Agent pools** > **Add pool**.
2. Pool type **Self-hosted**, name **HQ-OnPrem**.
3. **Untick "Grant access permission to all pipelines"**. Each pipeline that uses this pool must then be
   approved once. That stops any pipeline in the organisation running code on a server with DC rights.

### Step 5 - Personal Access Token (only for registration)

1. Azure DevOps > your avatar > **User settings** > **Personal access tokens** > **New Token**.
2. Name `HQ-AUTO1 agent registration`, expiry **1 day**, scope **Custom defined** > **Agent Pools: Read & manage**.
3. Paste it when `05-Install-AdoAgent.ps1` asks. **Revoke it afterwards** - the agent does not need it again.

## Security checklist (Tier 0)

- [ ] Only Tier 0 admins can log on (GPO: *Allow log on locally* / *Allow log on through RDS* = Domain Admins
      or a dedicated Tier 0 admin group). Put HQ-AUTO1 in a Tier 0 servers OU.
- [ ] No browsing, email or general admin work on this server.
- [ ] BitLocker on the OS drive (physical server).
- [ ] iDRAC/iLO on the management VLAN with a unique password, firmware current.
- [ ] Patched monthly, early in the cycle. Onboard to Azure Arc (`AzureArcOnboardingScript.ps1`) for update
      management and monitoring.
- [ ] Backed up (Veeam agent).
- [ ] Agent pool restricted to approved pipelines; `main` branch of `it-scripts` protected (pull request + review).
- [ ] gMSA only given the rights the jobs need. `-GrantDomainControllerAdmin` (step 4) only when the AD health
      check pipeline goes live.

## Outbound firewall (HTTPS 443)

The agent only makes outbound connections - no inbound rules are needed.

`dev.azure.com`, `*.dev.azure.com`, `download.agent.dev.azure.com`, `*.vsassets.io`, `*.visualstudio.com`,
`login.microsoftonline.com`, `management.azure.com`, `graph.microsoft.com`, `www.powershellgallery.com`,
`aka.ms`, `api.github.com`, `github.com`, `objects.githubusercontent.com`, `get.helm.sh`, `dl.k8s.io`.

## Not automated

- Veeam Backup & Replication Console (provides the Veeam PowerShell module) - install from the Veeam ISO.
- Linux agent for the on-prem Kubernetes bash scripts - separate build on the existing Linux cron host.

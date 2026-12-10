# IT Infrastructure Scripts

PowerShell, bash and Python used by CABI IT Infrastructure, including all the Grafana monitoring code
(collectors, alert rules, dashboard builders, hubs).

- **Source of truth:** private GitHub repo `evanssx1972/cabi-scripts` (planned move to CABI TFS / Azure DevOps).
- **Working copies:** `C:\Scripts` on each admin PC.
- **Secrets:** never in the repo. They live in `%USERPROFILE%\.cabi-secrets\` on each PC (see below).

## Rules

1. **Never commit secrets.** No passwords, API keys, tokens, `.pem`/`.pfx` files or `*key*.xml`. Scripts read secrets
   from `%USERPROFILE%\.cabi-secrets\` or environment variables. `.gitignore` blocks the common file types, but
   always look at what you are about to commit. If a secret ever does get pushed: **rotate it first**, then clean up.
2. **No version numbers in file names.** No `-v2`, `_old`, `OLD BEFORE CHANGE`. Git keeps every version: change
   the file, commit with a clear message.
3. **Output does not live with the scripts.** Reports, logs, CSV exports, audit dumps and run folders go to
   `C:\ScriptOutput` (or a share), not into the repo. `.gitignore` excludes `*.csv`, `*.log`, `*.zip`, `*.docx`,
   `*.xlsx`, `*.exe` and the audit folders, so they stay on your PC only and are **not backed up by Git**.
4. **Every script starts with a help header** (`.SYNOPSIS`, `.DESCRIPTION`, `.EXAMPLE`, `.NOTES` with owner).
5. **Name scripts Verb-Noun** using approved verbs (`Get-Verb`), e.g. `Get-MfaStatusReport.ps1`.
6. **The repo is the master copy.** Don't edit files directly on `kubernetes-master-01` or other servers. Change
   them here, commit, then deploy. If you had to hot-fix on a server, copy the change back the same day.
7. **Never `git push --force`, and never `git pull` from an unknown remote.** If Git refuses a push or pull, stop
   and find out why first.

## Secrets on each PC

| Secret | Where it lives | Used by |
|---|---|---|
| Freshservice API key | `%USERPROFILE%\.cabi-secrets\freshservice-key.txt` | `Get-MonthlyFacts.ps1`, `New-OpsTeamAgenda.ps1` |
| Freshservice API key (Planner sync) | `%APPDATA%\CabiWorkPlan\freshservice-key.xml` | `Sync-WorkPlanToPlanner.ps1` |
| Zabbix API token | `%USERPROFILE%\.cabi-secrets\zabbix-token.txt` or `$env:ZABBIX_API_TOKEN` | `Import-WugToZabbix.ps1`, `Remove-DuplicateHosts.ps1`, `Switch-WindowsToPassive.ps1` |
| Zabbix SNMP community | `$env:ZABBIX_SNMP_COMMUNITY` (user environment variable) | `Import-WugToZabbix.ps1` |
| AWS EC2 key pairs (`*.pem`) | `%USERPROFILE%\.cabi-secrets\` | `aws-rebuild-juno.ps1` saves new keys here |
| Grafana / collector credentials | Kubernetes Secrets on the cluster, and `~/.config/cabi/*.env` on `kubernetes-master-01` | Collectors, `publish_hubs.py` |

Only your own account can read `.cabi-secrets`. Add new secrets there, never in `C:\Scripts`:

```powershell
$v = Read-Host 'Value'; Set-Content "$env:USERPROFILE\.cabi-secrets\<name>.txt" $v.Trim(); Remove-Variable v
```

## How changes reach GitHub

### Automatic (hourly sync)

`Sync-Scripts.ps1` runs as the scheduled task **Sync C-Scripts** at logon and every hour. It commits **everything in
`C:\Scripts` that `.gitignore` doesn't exclude**, pulls the other laptop's changes, then pushes.
Log: `%LOCALAPPDATA%\Sync-Scripts.log`.

- Anything you save in `C:\Scripts` is on GitHub within the hour. Never drop a key, export or personal file there.
- If the log says `PULL FAILED`, the same file was changed on both laptops. Open VS Code, fix the conflict, commit,
  push.
- To review changes before they go up (for example while Claude is editing), pause it, then turn it back on:

```powershell
Disable-ScheduledTask -TaskName 'Sync C-Scripts'
Enable-ScheduledTask  -TaskName 'Sync C-Scripts'
```

### Manual (VS Code)

1. Open `C:\Scripts` in VS Code. Click **Sync** (or run `git pull`) to get the latest.
2. Make the change (or let Claude make it).
3. Open **Source Control** (Ctrl+Shift+G). Click each file to see what changed (red = removed, green = added).
   Check nothing secret is in it.
4. Type a short message saying *why* (e.g. "Meraki: alert on firmware out of date") and click **Commit**.
5. Click **Sync Changes** to push.

Undo an uncommitted change: right-click the file in Source Control, then **Discard Changes**.
See or restore an older version: right-click the file, then **Open Timeline**. Or in PowerShell:

```powershell
git log --oneline -- Meraki\meraki-metrics.py          # list versions
git checkout <hash> -- Meraki\meraki-metrics.py        # bring one back, then commit
```

## Working with Claude

- Claude edits files in `C:\Scripts` through the Claude desktop app (the folder must be added to the chat). It can't
  run Git or commands on your PC: you review, commit and deploy.
- Pause the hourly sync first if you want to read Claude's changes before they are pushed.
- Claude gives the install/deploy commands with every change. Run them from `C:\Scripts` (not `C:\Windows\System32`).

## Deploying to the Kubernetes master

The Grafana code runs on `kubernetes-master-01`. After committing:

```powershell
powershell -ExecutionPolicy Bypass -File C:\Scripts\deploy-to-master.ps1               # everything it knows about
powershell -ExecutionPolicy Bypass -File C:\Scripts\deploy-to-master.ps1 -Only hubs    # just republish the hubs
```

For anything `deploy-to-master.ps1` doesn't cover yet, copy the folder with `scp` and run its `install-*.sh` on the
master, as given with the change.

## Setting up a new PC

```powershell
git clone https://github.com/evanssx1972/cabi-scripts.git C:\Scripts
$s = "$env:USERPROFILE\.cabi-secrets"; New-Item -ItemType Directory -Force $s | Out-Null
icacls $s /inheritance:r /grant:r "$(whoami):(OI)(CI)F"
# then add the secrets from the table above, and register the sync task (see the header of Sync-Scripts.ps1)
```

## Inventory

Status: **Active** = in use, **Review** = check if still needed, **Archive** = superseded, keep for reference only.

### AKS / Kubernetes

| Script | Purpose | Status |
|---|---|---|
| `Map-AksEnvironment.ps1` | Read-only discovery of the AKS platform (DevOps, Terraform, Azure, K8s); writes `aks-map-<date>\` + zip | Active |
| `Map-AksOperations.ps1` | Read-only discovery of how AKS is operated (deployments, access, alerts); writes `aks-ops-<date>\` + zip | Active |
| `Invoke-TerraformAudit.ps1` | Read-only audit of the AKS Terraform estate (service connections, state storage, pipelines, policies) | Active |
| `Check-AksPodsAlert.ps1` | Read-only health check of the `akspodsalert` Logic App | Active |
| `Update-AksPodsAlert-v2.ps1` | Updates the `akspodsalert` Logic App emails (backs up first, `-Restore` to roll back) | Active - rename to `Update-AksPodsAlert.ps1` once v1 is archived |
| `aks_savingsplan_calculator.ps1` | Estimates AKS savings-plan cost from node VM sizes | Review |
| `aks-module-main.tf` | Terraform AKS module reference copy | Review - lives in the Platform-AKS repo already? |
| `AKS Terraform - How It Works.docx` | Explainer document | Reference |
| `K8s\aks-tools.ps1` | Short read-only AKS commands (`aks-help`). **Dot-sourced from your PowerShell profile** - update `$PROFILE` if moved | Active |
| `K8s\aks-health-summary.sh` | Daily AKS health email (runs via cron on Linux host) | Active |
| `K8s\Cert Check.sh` | Certificate expiry check (cert-manager, on-prem sites, kubeadm) | Active |

### Azure DevOps

| Script | Purpose | Status |
|---|---|---|
| `Check-AzDoLeaver.ps1` | Read-only audit of Azure DevOps for traces of a leaver | Active |

### Microsoft 365 / Entra ID / Exchange

| Script | Purpose | Status |
|---|---|---|
| `ManageM365Licenses\ManageM365Licenses.ps1` | Licence report and management (Microsoft Graph) | Review (2023) |
| `Users\Assign-Licenses.PS1` | Assign a licence SKU to users from a CSV. Input path hard-coded: `C:\Scripts\Users\Users.csv` | Review (2024) |
| `Set-DefCalPermissions.ps1` | Set default calendar permissions on mailboxes (Exchange Online) | Review |
| `MFAStatusReport.ps1` | MFA registration status per user | Review (2024) |

### IT Operations work plan (Planner / SharePoint)

| Script | Purpose | Status |
|---|---|---|
| `Sync-WorkPlanToPlanner.ps1` | Loads the IT Operations work plan into the IT Infrastructure Planner plan | Active |
| `Grant-WorkPlanAutomation.ps1` | One-off: grants the Automation account's managed identity Graph permissions | One-off |
| `New-PlanAndChangesPage.ps1` | Builds the "IT Operations: Plan and Changes" SharePoint page (PnP) | Active |
| `planner-ids.csv`, `plan-and-changes-banner.png` | Supporting data for the above | Active |

### Active Directory

| Script | Purpose | Status |
|---|---|---|
| `AD Admin.ps1` | Interactive AD toolkit menu (inactive users, group exports, stale computers) | Review - rename `Start-ADToolkit.ps1` |
| `Daily-ADHealthCheck.ps1` | Daily AD health check, colour-coded HTML email | Active (v2.1) - test with `-NoEmail -Verbose` first |

### Servers / infrastructure

| Script | Purpose | Status |
|---|---|---|
| `Start-AutoServices.ps1` | Starts Automatic services that are stopped, with logging | Active |
| `AzureArcOnboardingScript.ps1` | Installs and connects the Azure Connected Machine (Arc) agent | Active |
| `End-to-End Certificate Deployment Script.ps1` | Imports PFX and binds it for IIS / RDS / Exchange. **Has a placeholder plain-text password on line 14 - change to a prompt** | Review - rename `Install-WildcardCertificate.ps1` |
| `HQ_Veeam_JobBuilder.ps1` | Creates Veeam jobs from `Backup_Schedule_Veeam_Master_HQ.xlsx`. Paths hard-coded to `C:\Scripts\` | Active |
| `Backup_Schedule_Veeam_Master_HQ.xlsx` | Input for the Veeam job builder | Active |

### Automation server build (HQ-AUTO1) and pipelines

| Script | Purpose | Status |
|---|---|---|
| `Servers\HQ-AUTO1\01..05-*.ps1` | Numbered build of the automation server (readiness check, rename, tools, gMSA, Azure DevOps agent). See `Servers\HQ-AUTO1\README.md` | Active |
| `pipelines\test-agent.yml` | Manual test pipeline for the HQ-OnPrem agent pool | Active |

### Workstation (personal)

| Script | Purpose | Status |
|---|---|---|
| `WinGetUpdate.ps1` | One-off: registers a daily 03:00 `winget upgrade --all` scheduled task | One-off |
| `MiracastToast.ps1.ps1` | Toast notification when MiracastPowerManager crashes (FortiClient VPN) | Rename to `.ps1` |
| `matrix.ps1` | "Matrix" screen effect - not an admin tool | Personal |

### To archive (superseded)

| File | Replaced by |
|---|---|
| `Map-AksEnvironment-v2.ps1` | Identical to `Map-AksEnvironment.ps1` - delete |
| `TerraformAudit.ps1` | `Invoke-TerraformAudit.ps1` (newer, scoped role queries, `--detect false`) |
| `Update-AksPodsAlert.ps1` (v1) | `Update-AksPodsAlert-v2.ps1` |
| `Sync-WorkPlanToPlannerOLD BEFORE CHANGE.ps1` | `Sync-WorkPlanToPlanner.ps1` (Git history replaces this) |
| `ManageM365Licenses.zip` | `ManageM365Licenses\` folder |

### Not in the repo (excluded by `.gitignore`)

| Item | Where it should live |
|---|---|
| `kubectl.exe`, `PsExec.exe` | `C:\Tools` on PATH, or install via winget (`winget install Kubernetes.kubectl`) |
| `aks-map-*\`, `aks-ops-*\`, `*.zip`, `terraform-audit-*.txt`, `AzDo-Leaver-Audit-*.csv`, `*.log` | `C:\ScriptOutput` |
| `akspodsalert-backup\` | `C:\ScriptOutput` - **keep**: holds the original Logic App definition used by `-Restore` |
| `freshservice-key.xml`, `body.json` | Secrets - keep local only, or move to SecretManagement |
| `Users\users.csv`, licence report CSVs | Contain personal data - keep local only |

## Hard-coded paths to fix when reorganising

| Script | Hard-coded path |
|---|---|
| `HQ_Veeam_JobBuilder.ps1` | `C:\Scripts\Backup_Schedule_Veeam_Master_HQ.xlsx`, `C:\Scripts\HQ_Veeam_JobBuilder.log` |
| `Users\Assign-Licenses.PS1` | `C:\Scripts\Users\Users.csv` |
| `Update-AksPodsAlert-v2.ps1` | `$BackupDir = 'C:\scripts\akspodsalert-backup'` |
| `Map-AksEnvironment.ps1`, `Map-AksOperations.ps1` | Write output folders into `C:\scripts\` |
| PowerShell profile | Dot-sources `C:\scripts\k8s\aks-tools.ps1` |

Replace with `$PSScriptRoot` (the script's own folder) for inputs and a `-OutputPath` parameter defaulting to
`C:\ScriptOutput` for outputs.

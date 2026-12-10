# IT Infrastructure Scripts

PowerShell and bash scripts used by CABI IT Infrastructure.
Source of truth: Azure DevOps repo `it-scripts`. `C:\Scripts` on each admin PC is a working copy of it.

## Rules

1. **Never commit secrets.** No passwords, API keys, PFX files or `*key*.xml`. Use `Read-Host -AsSecureString`,
   the SecretManagement module, managed identities or gMSAs. `.gitignore` blocks the common ones; still check
   `git status` before every commit.
2. **No version numbers in file names.** No `-v2`, `_old`, `OLD BEFORE CHANGE`. Git keeps every version: change
   the file, commit with a clear message.
3. **Output does not live with the scripts.** Reports, logs, CSV exports and run folders go to `C:\ScriptOutput`
   (or a share), not into the repo.
4. **Every script starts with a help header** (`.SYNOPSIS`, `.DESCRIPTION`, `.EXAMPLE`, `.NOTES` with owner).
5. **Name scripts Verb-Noun** using approved verbs (`Get-Verb`), e.g. `Get-MfaStatusReport.ps1`.

## Day-to-day workflow (VS Code)

1. Open `C:\Scripts` in VS Code. Before starting, click **Sync** (or run `git pull`) to get the latest.
2. Make the change (or let Claude make it).
3. Open the **Source Control** panel (Ctrl+Shift+G). Click a file to see exactly what changed (red = removed,
   green = added).
4. Type a short message saying *why* (e.g. "Fix DNS false positive on RODCs") and click **Commit**.
5. Click **Sync Changes** to push to Azure DevOps.

Undo an uncommitted change: right-click the file in Source Control, then **Discard Changes**.
Go back to an older version: in Azure DevOps, open the file, then **History**.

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

###############################################################################
# EXCEL‑DRIVEN VEEAM BACKUP JOB BUILDER (HQ‑ONLY, NO VMWARE TAGS)
# Auto‑creates Veeam jobs from Backup_Schedule_Veeam_Master_HQ.xlsx
# Adds VMs individually, assigns correct repo, enables AAP for:
# INFRA / APPS / DEV / MARKLOGIC / FINANCE
###############################################################################

Write-Host "Loading Veeam Backup PowerShell module..."
Import-Module Veeam.Backup.PowerShell -ErrorAction Stop

Write-Host "Loading ImportExcel module..."
Import-Module ImportExcel -ErrorAction Stop

# -------------------------
# CONFIGURATION
# -------------------------
$ExcelFile = "C:\Scripts\Backup_Schedule_Veeam_Master_HQ.xlsx"
$LogFile   = "C:\Scripts\HQ_Veeam_JobBuilder.log"
$DryRun    = $false     # Change to $false to apply changes

# AAP-enabled workload groups
$AAPGroups = @("INFRA","APPS","DEV","MARKLOGIC","FINANCE")

# -------------------------
# LOGGING FUNCTION
# -------------------------
function Write-Log {
    param([string]$Message)
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    Add-Content -Path $LogFile -Value "$ts : $Message"
}

Write-Log "=== HQ Veeam Job Builder START ==="

# -------------------------
# LOAD EXCEL DATA
# -------------------------
if (-not (Test-Path $ExcelFile)) {
    Write-Host "ERROR: Excel file not found: $ExcelFile" -ForegroundColor Red
    Write-Log  "ERROR: Excel file missing."
    exit
}

Write-Host "Importing HQ backup schedule..."
$Rows = Import-Excel -Path $ExcelFile

# -------------------------
# FILTER ACTIVE SYSTEMS
# -------------------------
$ActiveSys = $Rows | Where-Object { $_.'Status' -eq 'Active' }

# -------------------------
# GROUP BY HQ JOB NAME
# -------------------------
$JobGroups = $ActiveSys | Group-Object 'Veeam Backup Job'

foreach ($jobGroup in $JobGroups) {

    $JobName = $jobGroup.Name
    $Systems = $jobGroup.Group

    Write-Host "Processing Job: $JobName" -ForegroundColor Cyan
    Write-Log  "Processing Job: $JobName"

    # -------------------------
    # GET REPOSITORY
    # -------------------------
    $RepoName = $Systems[0].'Veeam Backup Copy Target'
    $RepoObj  = Get-VBRBackupRepository | Where-Object { $_.Name -eq $RepoName }

    if (-not $RepoObj) {
        Write-Host "Repository not found: $RepoName" -ForegroundColor Red
        Write-Log  "ERROR: Repository missing: $RepoName"
        continue
    }

    # -------------------------
    # CREATE JOB IF MISSING
    # -------------------------
    $Job = Get-VBRJob | Where-Object { $_.Name -eq $JobName }

    if (-not $Job) {
        if ($DryRun) {
            Write-Host "[DRY‑RUN] Would create Veeam job: $JobName → Repo: $RepoName"
            Write-Log  "[DRY‑RUN] Would create job $JobName"
        } else {
            Write-Host "Creating Veeam job: $JobName"
            Write-Log  "Creating job: $JobName"
            $Job = Add-VBRViJob -Name $JobName -BackupRepository $RepoObj -Description "HQ Auto‑Generated Job"
        }
    }

    # -------------------------
    # ADD EACH VM TO THE JOB
    # -------------------------
    foreach ($system in $Systems) {

        $VMName = $system.'System Name'
        Write-Host "   Adding VM: $VMName"
        Write-Log  "   Processing VM: $VMName"

        $VMObject = Find-VBRViEntity -Name $VMName

        if (-not $VMObject) {
            Write-Host "   WARNING: VM NOT FOUND: $VMName" -ForegroundColor Yellow
            Write-Log  "   WARNING: VM not found in vCenter: $VMName"
            continue
        }

        if ($DryRun) {
            Write-Host "   [DRY‑RUN] Would add VM → $VMName"
            Write-Log  "   [DRY‑RUN] Would add VM $VMName"
        } else {
            Add-VBRViJobObject -Job $Job -Entities $VMObject
        }
    }

    # -------------------------
    # ENABLE AAP FOR SELECTED WORKLOAD GROUPS
    # -------------------------
    $WorkloadType = $Systems[0].'Workload Group'

    if ($AAPGroups -contains $WorkloadType) {

        Write-Host "   AAP Required → $WorkloadType" -ForegroundColor Magenta
        Write-Log  "   AAP Enabled for $JobName ($WorkloadType)"

        if (-not $DryRun) {
            $Options = Get-VBRJobOptions -Job $Job
            $Options.ViAppAwareOptions.Enabled = $true
            Set-VBRJobOptions -Job $Job -Options $Options
        }

    } else {
        Write-Host "   AAP not required for workload group: $WorkloadType"
        Write-Log  "   AAP skipped for: $WorkloadType"
    }
}

Write-Host "HQ Backup Job Builder complete." -ForegroundColor Green
Write-Host "Log saved to $LogFile"
Write-Log "=== HQ Veeam Job Builder COMPLETE ==="
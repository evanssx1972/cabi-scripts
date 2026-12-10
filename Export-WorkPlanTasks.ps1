<#
  Export-WorkPlanTasks.ps1
  Saves the Work plan tab (tasks.csv) and the Capacity tab's quarterly table (capacity.csv) of
  IT_Operations_Work_Plan_2026-2027.xlsx, and optionally uploads both to Azure Blob Storage, where the
  on-prem workplan-collector CronJob reads them for the Grafana Director scorecard.

  Run it as the last step of the Azure Automation runbook, after the workbook has been refreshed and saved:
      .\Export-WorkPlanTasks.ps1 -WorkbookPath $localCopy -StorageAccount <account> -Container workplan
  Without -StorageAccount it only writes the CSVs next to the workbook.

  Needs the ImportExcel module (in Azure Automation: Modules > Add ImportExcel; and Az.Accounts + Az.Storage
  for the upload). It reads the values Excel last saved, so it must run after the save.
  The upload signs in with the Automation account's managed identity, which needs the
  "Storage Blob Data Contributor" role on the container (nothing else).
#>
param(
    [Parameter(Mandatory)] [string] $WorkbookPath,
    [string] $OutFile = (Join-Path (Split-Path $WorkbookPath -Parent) 'tasks.csv'),
    [string] $CapacityFile = (Join-Path (Split-Path $WorkbookPath -Parent) 'capacity.csv'),
    [string] $StorageAccount,
    [string] $Container = 'workplan'
)
$ErrorActionPreference = 'Stop'
Import-Module ImportExcel

# Row 4 holds the headers on the Work plan tab; month columns are dates, so take only what the dashboard uses.
$rows = Import-Excel -Path $WorkbookPath -WorksheetName 'Work plan' -StartRow 4 -DataOnly

function Fmt-Date($v) {
    if ($null -eq $v -or $v -eq '') { return '' }
    if ($v -is [datetime]) { return $v.ToString('yyyy-MM-dd') }
    if ($v -is [double])   { return [datetime]::FromOADate($v).ToString('yyyy-MM-dd') }
    try { return ([datetime]$v).ToString('yyyy-MM-dd') } catch { return "$v" }
}

$out = foreach ($r in $rows) {
    if (-not $r.ID -or "$($r.ID)" -notmatch '^W\d+') { continue }
    [pscustomobject]@{
        id          = $r.ID
        workstream  = $r.Workstream
        task        = $r.Task
        owner       = $r.Owner
        support     = $r.Support
        start       = Fmt-Date $r.Start
        due         = Fmt-Date $r.Due
        due_quarter = $r.'Due quarter'
        effort_days = $r.'Effort (days)'
        priority    = $r.Priority
        status      = $r.Status
        health      = $r.Health
        goal        = ("$($r.'Team goal')" -split ':')[0]
        source      = $r.Source
    }
}

$out | Export-Csv -Path $OutFile -NoTypeInformation -Encoding UTF8
Write-Output "Wrote $($out.Count) tasks to $OutFile"
if ($out.Count -lt 50) { throw "Only $($out.Count) tasks found on the Work plan tab - not uploading" }

# Capacity tab: the "By quarter: planned / available days and utilisation" table
$cap = Import-Excel -Path $WorkbookPath -WorksheetName 'Capacity' -NoHeader -DataOnly
$start = 0
for ($i = 0; $i -lt $cap.Count; $i++) { if ("$($cap[$i].P1)" -like 'By quarter*') { $start = $i; break } }
$capOut = @()
if ($start) {
    $hdr = $cap[$start + 1].PSObject.Properties | ForEach-Object { "$($_.Value)" }
    for ($i = $start + 2; $i -lt $cap.Count; $i++) {
        $r = @($cap[$i].PSObject.Properties | ForEach-Object { $_.Value })
        if (-not $r[0] -or "$($r[0])" -eq 'Total' -or -not ($r[1] -is [double] -or $r[1] -is [int])) { break }
        for ($c = 1; $c -lt $hdr.Count; $c++) {
            if ($hdr[$c] -like '* planned' -and $r[$c + 1]) {
                $capOut += [pscustomobject]@{
                    person = $r[0]; quarter = $hdr[$c] -replace ' planned$', ''
                    planned_days = [math]::Round([double]$r[$c], 1); available_days = [math]::Round([double]$r[$c + 1], 1)
                    utilisation = [math]::Round([double]$r[$c] / [double]$r[$c + 1], 3)
                }
            }
        }
    }
}
if ($capOut.Count) {
    $capOut | Export-Csv -Path $CapacityFile -NoTypeInformation -Encoding UTF8
    Write-Output "Wrote $($capOut.Count) capacity rows to $CapacityFile"
} else { Write-Warning "Capacity table not found - capacity.csv not written" }

if ($StorageAccount) {
    Import-Module Az.Accounts, Az.Storage
    Connect-AzAccount -Identity | Out-Null
    $ctx = New-AzStorageContext -StorageAccountName $StorageAccount -UseConnectedAccount
    $files = @(@{ f = $OutFile; n = 'tasks.csv' })
    if ($capOut.Count) { $files += @{ f = $CapacityFile; n = 'capacity.csv' } }
    foreach ($x in $files) {
        Set-AzStorageBlobContent -File $x.f -Container $Container -Blob $x.n -Context $ctx -Force `
            -Properties @{ ContentType = 'text/csv; charset=utf-8' } | Out-Null
        Write-Output "Uploaded $($x.n) to $StorageAccount/$Container"
    }
}

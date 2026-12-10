<#
.SYNOPSIS
  READ-ONLY health check for the AKS pod-failure alert (Logic App 'akspodsalert').
  Shows the Office 365 connection status and the recent runs, with the failing step of each failed run.
  Run it before the fix (to confirm the problem) and after (to confirm emails now send).

.EXAMPLE
  cd C:\scripts
  .\Check-AksPodsAlert.ps1
#>
param(
  [string]$Subscription  = '5fe68b07-2c76-43d6-82e7-cf27c270d878',
  [string]$ResourceGroup = 'production-aks',
  [string]$LogicApp      = 'akspodsalert',
  [string]$Connection    = 'office365',
  [int]$Top              = 25
)
az account set --subscription $Subscription
$tok  = az account get-access-token --resource https://management.azure.com/ --query accessToken -o tsv
$hdr  = @{ Authorization = "Bearer $tok" }
$base = "https://management.azure.com/subscriptions/$Subscription/resourceGroups/$ResourceGroup/providers"

Write-Host "`n== Office 365 connection '$Connection' ==" -ForegroundColor Cyan
$c = Invoke-RestMethod -Headers $hdr -Uri "$base/Microsoft.Web/connections/$($Connection)?api-version=2016-06-01"
"Signed in as : $($c.properties.displayName)"
foreach ($s in $c.properties.statuses) {
  "Status      : $($s.status)"
  if ($s.error) { "Error       : $($s.error.code) - $($s.error.message)" }
}

Write-Host "`n== Last $Top runs of Logic App '$LogicApp' ==" -ForegroundColor Cyan
$runs = (Invoke-RestMethod -Headers $hdr -Uri "$base/Microsoft.Logic/workflows/$LogicApp/runs?api-version=2019-05-01&`$top=$Top").value
$rows = foreach ($r in $runs) {
  $failedStep = ''
  if ($r.properties.status -eq 'Failed') {
    $acts = (Invoke-RestMethod -Headers $hdr -Uri "$base/Microsoft.Logic/workflows/$LogicApp/runs/$($r.name)/actions?api-version=2019-05-01").value
    $failedStep = ($acts | Where-Object { $_.properties.status -eq 'Failed' } | ForEach-Object { "$($_.name): $($_.properties.error.message)" }) -join ' | '
  }
  [pscustomobject]@{ Started = $r.properties.startTime; Status = $r.properties.status; FailedStep = $failedStep }
}
$rows | Format-Table -AutoSize -Wrap | Out-String -Width 300 | Write-Host
$fails = @($rows | Where-Object Status -eq 'Failed').Count
Write-Host "$fails of $(@($rows).Count) recent runs failed." -ForegroundColor $(if ($fails) { 'Yellow' } else { 'Green' })

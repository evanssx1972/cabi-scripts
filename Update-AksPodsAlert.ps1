<#
.SYNOPSIS
  Enriches the AKS pod-failure alert emails (Logic App 'akspodsalert') and fixes the false "recovered" emails.

.DESCRIPTION
  Changes made to the Logic App definition:
    1. RunQuery          - new KQL: cut-off 6m -> 15m (stops flapping), adds Owner, Node, Restarts, PodAge, Error message
    2. NormalizeCurrent  - passes the new columns through
    3. FailureHtml       - adds table headers: Owner, Restarts, Error, Check with
    4. AppendFailureHtml - adds the matching cells incl. a 'kubectl describe pod' command
    5. Both emails       - time zone 'India Standard Time' -> 'GMT Standard Time'

  SAFE BY DEFAULT: without -Apply it only backs up the current definition and writes the proposed one
  to C:\scripts\akspodsalert-backup\ so you can compare them. Nothing in Azure changes.

.EXAMPLE
  .\Update-AksPodsAlert.ps1            # preview only (backup + proposed definition)
  .\Update-AksPodsAlert.ps1 -Apply     # make the change
  .\Update-AksPodsAlert.ps1 -Restore C:\scripts\akspodsalert-backup\akspodsalert-original-20261105-1300.json
#>
param(
  [switch]$Apply,
  [string]$Restore,
  [string]$Subscription  = '5fe68b07-2c76-43d6-82e7-cf27c270d878',
  [string]$ResourceGroup = 'production-aks',
  [string]$LogicApp      = 'akspodsalert',
  [string]$BackupDir     = 'C:\scripts\akspodsalert-backup'
)
$ErrorActionPreference = 'Stop'
az account set --subscription $Subscription
$tok = az account get-access-token --resource https://management.azure.com/ --query accessToken -o tsv
$hdr = @{ Authorization = "Bearer $tok" }
$url = "https://management.azure.com/subscriptions/$Subscription/resourceGroups/$ResourceGroup/providers/Microsoft.Logic/workflows/$($LogicApp)?api-version=2019-05-01"
New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
$stamp = Get-Date -f yyyyMMdd-HHmm

function Put-Workflow($wf) {
  # Strip read-only properties, then PUT the whole workflow back (UTF-8 so the emoji survive)
  $props = [ordered]@{}
  foreach ($p in $wf.properties.PSObject.Properties) {
    if ($p.Name -notin 'provisioningState','createdTime','changedTime','version','accessEndpoint','endpointsConfiguration','sku') { $props[$p.Name] = $p.Value }
  }
  $body = [ordered]@{ location = $wf.location; tags = $wf.tags; properties = $props } | ConvertTo-Json -Depth 100
  Invoke-RestMethod -Method Put -Uri $url -Headers $hdr -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
}

# ---------------------------------------------------------------- restore
if ($Restore) {
  $wf = Get-Content $Restore -Raw | ConvertFrom-Json -DateKind String
  Put-Workflow $wf
  Write-Host "Restored $LogicApp from $Restore" -ForegroundColor Green
  return
}

# ---------------------------------------------------------------- backup current
$raw = (Invoke-WebRequest -Uri $url -Headers $hdr).Content
$orig = Join-Path $BackupDir "akspodsalert-original-$stamp.json"
Set-Content -Path $orig -Value $raw -Encoding utf8
Write-Host "Backed up current definition to $orig"
$wf = $raw | ConvertFrom-Json -DateKind String
$a  = $wf.properties.definition.actions

if ($a.NormalizeCurrent.inputs.select.PSObject.Properties.Name -contains 'Owner') {
  Write-Host "Already enriched - nothing to do." -ForegroundColor Yellow; return
}

# ---------------------------------------------------------------- 1. query
$a.RunQuery.inputs.body = @'
let eval_window   = 15m;
let active_cutoff = 15m;   // was 6m - caused false "recovered" emails
let failingReasons = dynamic(["CrashLoopBackOff","ImagePullBackOff","ErrImagePull","CreateContainerConfigError","OOMKilled"]);
let events = KubeEvents
    | where TimeGenerated > ago(30m) and KubeEventType == "Warning"
    | summarize arg_max(TimeGenerated, Reason, Message) by Namespace, Name
    | project Namespace, Name, EventReason = Reason, EventMessage = Message;
KubePodInventory
| where TimeGenerated > ago(eval_window)
| summarize arg_max(TimeGenerated, *) by ClusterName, Namespace, Name
| where TimeGenerated > ago(active_cutoff)
| where PodStatus in ("Failed","Pending") or ContainerStatusReason in (failingReasons)
| join kind=leftouter events on Namespace, Name
| project ClusterName, Namespace, Name, PodStatus, ContainerStatusReason,
          Owner     = strcat(ControllerKind, "/", ControllerName),
          Node      = Computer,
          Restarts  = ContainerRestartCount,
          PodAge    = format_timespan(now() - PodCreationTimeStamp, "d.hh:mm"),
          Error     = substring(EventMessage, 0, 300),
          TimeGenerated
| order by Namespace asc, Name asc
'@

# ---------------------------------------------------------------- 2. pass columns through
$sel = $a.NormalizeCurrent.inputs.select
foreach ($k in 'Owner','Node','Restarts','PodAge','Error') {
  $sel | Add-Member -NotePropertyName $k -NotePropertyValue "@item()?['$k']" -Force
}

# ---------------------------------------------------------------- 3. headers
$td = 'border:1px solid #ddd;padding:8px;'
$hdrVar = $a.FailureHtml.inputs.variables[0]
$hdrMarker = ">Reason</th>"
if (-not $hdrVar.value.Contains($hdrMarker)) { throw "Could not find the Reason header in FailureHtml - stopping, nothing changed." }
$newHeaders = "$hdrMarker`n<th style=`"$td`">Owner</th>`n<th style=`"$td`">Restarts</th>`n<th style=`"$td`">Error</th>`n<th style=`"$td`">Check with</th>"
$i = $hdrVar.value.IndexOf($hdrMarker)
$hdrVar.value = $hdrVar.value.Substring(0, $i) + $newHeaders + $hdrVar.value.Substring($i + $hdrMarker.Length)

# ---------------------------------------------------------------- 4. row cells
$row = $a.ForEachFailureRows.actions.AppendFailureHtml.inputs
$rowMarker = "@{item()?['Reason']}</td>"
if (-not $row.value.Contains($rowMarker)) { throw "Could not find the Reason cell in AppendFailureHtml - stopping, nothing changed." }
$newCells = "$rowMarker`n<td style=`"$td`">@{item()?['Owner']}</td>`n<td style=`"$td`">@{item()?['Restarts']}</td>`n<td style=`"$td`">@{item()?['Error']}</td>`n<td style=`"$($td)font-family:Consolas;`">kubectl describe pod @{item()?['Pod']} -n @{item()?['Namespace']}</td>"
$j = $row.value.IndexOf($rowMarker)
$row.value = $row.value.Substring(0, $j) + $newCells + $row.value.Substring($j + $rowMarker.Length)

# ---------------------------------------------------------------- 5. time zone
foreach ($m in @($a.IfNewFailures.actions.SendFailureEmail.inputs.body, $a.IfRecoveredKeys.actions.SendRecoveryEmail.inputs.body)) {
  $m.Body = $m.Body.Replace("'India Standard Time'", "'GMT Standard Time'")
}

# ---------------------------------------------------------------- save / apply
$proposed = Join-Path $BackupDir "akspodsalert-proposed-$stamp.json"
$wf | ConvertTo-Json -Depth 100 | Set-Content -Path $proposed -Encoding utf8
Write-Host "Proposed definition written to $proposed"

if (-not $Apply) {
  Write-Host "`nPREVIEW ONLY - nothing changed in Azure. Re-run with -Apply to make the change." -ForegroundColor Yellow
  Write-Host "To undo after applying:  .\Update-AksPodsAlert.ps1 -Restore `"$orig`""
  return
}
Put-Workflow $wf
Write-Host "`nUpdated $LogicApp." -ForegroundColor Green
Write-Host "Test:  kubectl run alert-test -n test --image=doesnotexist/nope   (then .\Check-AksPodsAlert.ps1 after ~10 min)"
Write-Host "Undo:  .\Update-AksPodsAlert.ps1 -Restore `"$orig`""

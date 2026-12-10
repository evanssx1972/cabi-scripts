<#
.SYNOPSIS
  v2 of the AKS pod-failure alert emails (Logic App 'akspodsalert'): clear subjects, plain-English diagnosis,
  one card per failing pod, UK time, and portal links. Works whether or not v1 was applied.

.DESCRIPTION
  Subject:  [PROD] 🚨 AKS: eva-api-7f9c failing – CrashLoopBackOff (12 restarts)
            [PROD] 🚨 AKS: 3 new pods failing          (when several fail at once)
  Body:     summary line, then a card per failing pod with:
            environment, namespace/pod, reason, restarts, pod age, node, owner (Deployment/CronJob),
            likely cause + first action, the Kubernetes error message, and the kubectl commands to run.
  Also:     15-minute cut-off (no false recoveries), times in UK time, links to the portal.

  SAFE BY DEFAULT: without -Apply it only backs up the current definition and writes the proposed one.

.EXAMPLE
  .\Update-AksPodsAlert-v2.ps1            # preview only
  .\Update-AksPodsAlert-v2.ps1 -Apply     # make the change
  .\Update-AksPodsAlert-v2.ps1 -Restore C:\scripts\akspodsalert-backup\akspodsalert-original-<date>.json
#>
param(
  [switch]$Apply,
  [string]$Restore,
  [string]$Subscription  = '5fe68b07-2c76-43d6-82e7-cf27c270d878',
  [string]$ResourceGroup = 'production-aks',
  [string]$LogicApp      = 'akspodsalert',
  [string]$Cluster       = 'aks-production',
  [string]$BackupDir     = 'C:\scripts\akspodsalert-backup'
)
$ErrorActionPreference = 'Stop'
az account set --subscription $Subscription
$tok = az account get-access-token --resource https://management.azure.com/ --query accessToken -o tsv
$hdr = @{ Authorization = "Bearer $tok" }
$url = "https://management.azure.com/subscriptions/$Subscription/resourceGroups/$ResourceGroup/providers/Microsoft.Logic/workflows/$($LogicApp)?api-version=2019-05-01"
New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
$stamp = Get-Date -f yyyyMMdd-HHmm

function FromJson([string]$s) {
  if ((Get-Command ConvertFrom-Json).Parameters.ContainsKey('DateKind')) { $s | ConvertFrom-Json -DateKind String } else { $s | ConvertFrom-Json }
}
function Put-Workflow($wf) {
  $props = [ordered]@{}
  foreach ($p in $wf.properties.PSObject.Properties) {
    if ($p.Name -notin 'provisioningState','createdTime','changedTime','version','accessEndpoint','endpointsConfiguration','sku') { $props[$p.Name] = $p.Value }
  }
  $body = [ordered]@{ location = $wf.location; tags = $wf.tags; properties = $props } | ConvertTo-Json -Depth 100
  Invoke-RestMethod -Method Put -Uri $url -Headers $hdr -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
}

if ($Restore) {
  Put-Workflow (FromJson (Get-Content $Restore -Raw))
  Write-Host "Restored $LogicApp from $Restore" -ForegroundColor Green
  return
}

# ---------------------------------------------------------------- backup current
$raw  = (Invoke-WebRequest -Uri $url -Headers $hdr).Content
$orig = Join-Path $BackupDir "akspodsalert-original-$stamp.json"
Set-Content -Path $orig -Value $raw -Encoding utf8
Write-Host "Backed up current definition to $orig"
$wf = FromJson $raw
$a  = $wf.properties.definition.actions
if ($a.ForEachFailureRows.actions.AppendFailureHtml.inputs.value -like '*Likely cause*') {
  Write-Host "v2 is already applied - nothing to do." -ForegroundColor Yellow; return
}
foreach ($need in 'RunQuery','NormalizeCurrent','FailureHtml','ForEachFailureRows','FailureHtmlClose','IfNewFailures','IfRecoveredKeys') {
  if (-not $a.$need) { throw "Logic App has no '$need' step - its design has changed; stopping, nothing changed." }
}

# ---------------------------------------------------------------- 1. query: diagnosis + context
$a.RunQuery.inputs.body = @'
let eval_window   = 15m;
let active_cutoff = 15m;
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
| extend Reason = case(isnotempty(ContainerStatusReason), ContainerStatusReason, isnotempty(EventReason), EventReason, PodStatus)
| extend Diagnosis = case(
    Reason in ("ImagePullBackOff","ErrImagePull"), "The image or tag can't be pulled. Check the image tag in the latest release exists on Docker Hub, and that the Docker Hub login (dockerhub-cabi) still works.",
    Reason == "CrashLoopBackOff", "The app starts and then crashes. Check its logs from the last crash (kubectl logs ... --previous). Common causes: bad config, missing setting, database unreachable, or file permission errors.",
    Reason == "OOMKilled", "The app ran out of memory and was killed. Raise its memory limit in the Helm values, or look for a memory leak.",
    Reason == "CreateContainerConfigError", "A secret or config value the app needs is missing. Check the release's secrets and config.",
    EventReason in ("FailedMount","FailedAttachVolume") or EventMessage has "mount", "Storage could not be mounted. Check the volume exists and its permissions - non-root (.NET 8+) apps need fsGroup set.",
    EventReason == "FailedScheduling", "No node has room for this pod. Check cluster capacity and the autoscaler (3-5 nodes).",
    PodStatus == "Failed", "The pod exited with an error. Check its logs.",
    "The pod is stuck starting. Run kubectl describe pod and read the Events section at the bottom.")
| project ClusterName, Namespace, Name, PodStatus, Reason, ContainerStatusReason,
          Env       = iff(Namespace == "production", "PROD", "NON-PROD"),
          Owner     = iff(isempty(ControllerName), "-", strcat(ControllerKind, " ", ControllerName)),
          Node      = Computer,
          Restarts  = ContainerRestartCount,
          PodAge    = format_timespan(now() - PodCreationTimeStamp, "d'd 'hh'h 'mm'm'"),
          Error     = iff(isempty(EventMessage), "-", substring(EventMessage, 0, 400)),
          Diagnosis,
          TimeGenerated
| order by Env desc, Namespace asc, Name asc
'@

# ---------------------------------------------------------------- 2. columns (Key formula unchanged so existing state still matches)
$a.NormalizeCurrent.inputs.select = [ordered]@{
  Cluster   = "@item()?['ClusterName']"
  Namespace = "@item()?['Namespace']"
  Pod       = "@coalesce(item()?['PodName'], item()?['Name'])"
  Status    = "@item()?['PodStatus']"
  Reason    = "@coalesce(item()?['Reason'], item()?['ContainerStatusReason'])"
  Time      = "@item()?['TimeGenerated']"
  Key       = "@concat(item()?['ClusterName'],'/',item()?['Namespace'],'/',coalesce(item()?['PodName'], item()?['Name']))"
  Env       = "@item()?['Env']"
  Owner     = "@item()?['Owner']"
  Node      = "@item()?['Node']"
  Restarts  = "@item()?['Restarts']"
  PodAge    = "@item()?['PodAge']"
  Error     = "@item()?['Error']"
  Diagnosis = "@item()?['Diagnosis']"
}

# ---------------------------------------------------------------- 3. one card per failing pod
$a.FailureHtml.inputs.variables[0].value = ''
$a.ForEachFailureRows.actions.AppendFailureHtml.inputs.value = @'
<div style="border-left:6px solid @{if(equals(item()?['Env'],'PROD'),'#d13438','#ca5010')};background:#faf9f8;padding:12px 16px;margin:12px 0;font-family:Segoe UI,Arial,sans-serif;font-size:14px;">
<div style="font-size:16px;font-weight:600;">[@{item()?['Env']}] @{item()?['Namespace']} / @{item()?['Pod']}</div>
<div style="margin-top:4px;color:#323130;"><b style="color:#d13438;">@{item()?['Reason']}</b> &nbsp;·&nbsp; Restarts: <b>@{item()?['Restarts']}</b> &nbsp;·&nbsp; Pod age: @{item()?['PodAge']} &nbsp;·&nbsp; Node: @{item()?['Node']}</div>
<div style="margin-top:4px;color:#605e5c;">Owner: @{item()?['Owner']}</div>
<div style="margin-top:10px;"><b>Likely cause:</b> @{item()?['Diagnosis']}</div>
<div style="margin-top:6px;"><b>Kubernetes says:</b> <span style="color:#605e5c;">@{item()?['Error']}</span></div>
<div style="margin-top:10px;font-family:Consolas,monospace;font-size:12px;background:#f3f2f1;padding:8px;">kubectl describe pod @{item()?['Pod']} -n @{item()?['Namespace']}<br>kubectl logs @{item()?['Pod']} -n @{item()?['Namespace']} --previous</div>
</div>
'@
$a.FailureHtmlClose.inputs = "@variables('FailureHtml')"

# ---------------------------------------------------------------- 4. failure email: subject + body
$portal = "https://portal.azure.com/#resource/subscriptions/$Subscription/resourceGroups/$ResourceGroup/providers/Microsoft.ContainerService/managedClusters/$Cluster"
$fail = $a.IfNewFailures.actions.SendFailureEmail.inputs.body
$fail.Subject = @"
@{if(equals(length(body('FilterNewFailures')),1),
  concat('[', first(body('FilterNewFailures'))?['Env'], '] 🚨 AKS: ', first(body('FilterNewFailures'))?['Pod'], ' failing – ', first(body('FilterNewFailures'))?['Reason'], ' (', string(first(body('FilterNewFailures'))?['Restarts']), ' restarts)'),
  concat(if(contains(string(body('FilterNewFailures')), '"PROD"'), '[PROD]', '[NON-PROD]'), ' 🚨 AKS: ', string(length(body('FilterNewFailures'))), ' new pods failing'))}
"@.Trim()
$fail.Body = @"
<div style="font-family:Segoe UI,Arial,sans-serif;font-size:14px;color:#323130;">
<p style="font-size:20px;font-weight:600;color:#d13438;margin:0 0 6px 0;">🚨 @{length(body('FilterNewFailures'))} new pod failure(s) on $Cluster</p>
<p style="margin:0 0 12px 0;">Detected @{convertTimeZone(utcNow(),'UTC','GMT Standard Time','dd MMM yyyy HH:mm')} (UK time). Every pod currently failing is listed below - newest problems are the ones not seen in earlier alerts.</p>
@{outputs('FailureHtmlClose')}
<p style="margin-top:16px;font-size:12px;color:#605e5c;">
<a href="$portal/workloads">Workloads in the Azure portal</a> &nbsp;·&nbsp; <a href="$portal/logs">Logs (Log Analytics)</a><br>
Log a ticket under <b>Azure → AKS → Application issue</b>. Production failures: tell the app's owning team. Non-production: for information.<br>
Sent by Logic App akspodsalert (resource group $ResourceGroup).</p>
</div>
"@

# ---------------------------------------------------------------- 5. recovery email: clearer, UK time
$rec = $a.IfRecoveredKeys.actions.SendRecoveryEmail.inputs.body
$rec.Subject = "@{if(equals(length(body('FilterRecoveredPods')),1), concat('✅ AKS recovered: ', first(body('FilterRecoveredPods'))), concat('✅ AKS: ', string(length(body('FilterRecoveredPods'))), ' pods recovered'))}"
$rec.Body = @"
<div style="font-family:Segoe UI,Arial,sans-serif;font-size:14px;color:#323130;">
<p style="font-size:20px;font-weight:600;color:#107c10;margin:0 0 6px 0;">✅ @{length(body('FilterRecoveredPods'))} pod(s) no longer failing on $Cluster</p>
<p style="margin:0 0 12px 0;">Checked @{convertTimeZone(utcNow(),'UTC','GMT Standard Time','dd MMM yyyy HH:mm')} (UK time). The pods below are healthy again, or were removed or replaced (e.g. by a new release).</p>
@{outputs('RecoveryHtmlClose')}
<p style="margin-top:16px;font-size:12px;color:#605e5c;"><a href="$portal/workloads">Workloads in the Azure portal</a> &nbsp;·&nbsp; Close any related ticket if the app is working.</p>
</div>
"@

# ---------------------------------------------------------------- save / apply
$proposed = Join-Path $BackupDir "akspodsalert-proposed-v2-$stamp.json"
$wf | ConvertTo-Json -Depth 100 | Set-Content -Path $proposed -Encoding utf8
Write-Host "Proposed definition written to $proposed"
if (-not $Apply) {
  Write-Host "`nPREVIEW ONLY - nothing changed in Azure. Re-run with -Apply to make the change." -ForegroundColor Yellow
  return
}
Put-Workflow $wf
Write-Host "`nUpdated $LogicApp to v2." -ForegroundColor Green
Write-Host "Test:  kubectl run alert-test3 -n test --image=doesnotexist/nope   (email within ~10 min)"
Write-Host "Undo:  .\Update-AksPodsAlert-v2.ps1 -Restore `"$orig`""

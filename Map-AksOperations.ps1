<#
.SYNOPSIS
  READ-ONLY discovery of how the AKS platform is operated: app deployments, access, alerts and secrets.
  Makes NO changes. Secret VALUES are never read - names, dates and who-has-access only.

.DESCRIPTION
  Creates C:\scripts\aks-ops-<date>\ plus a .zip to upload to Claude.

    10-19  Azure DevOps (whole organisation): projects, repos, pipelines, classic releases,
           which pipelines use each service connection, what runs on each agent pool,
           users and licences, organisation admins, wiki pages
    20-29  Azure (whole subscription, ignores any az default resource group): resources,
           alert rules, action groups (who gets alerts), Logic Apps and their email recipients,
           API connections, Key Vaults (who has access, secret names + expiry)
    30-39  Kubernetes: how each app was deployed (Helm / kubectl / Terraform), Helm releases,
           image pull secrets, Key Vault CSI mappings, certificates and their expiry,
           Let's Encrypt contacts, cluster-admin bindings, secret inventory (names only)

  Uses REST calls with your az login token, so it avoids Windows quoting problems.

.EXAMPLE
  cd C:\scripts
  .\Map-AksOperations.ps1
#>
param(
  [string]$OrgName      = 'CABIADS',
  [string]$Subscription = '5fe68b07-2c76-43d6-82e7-cf27c270d878',   # WIRE Project
  [string]$OutRoot      = 'C:\scripts',
  [int]$HistoryTop      = 50,
  [switch]$SkipKubernetes
)

$Org   = "https://dev.azure.com/$OrgName"
$Vsrm  = "https://vsrm.dev.azure.com/$OrgName"
$Vsaex = "https://vsaex.dev.azure.com/$OrgName"
$Arm   = 'https://management.azure.com'
$stamp = Get-Date -f yyyyMMdd-HHmm
$Out   = Join-Path $OutRoot "aks-ops-$stamp"
New-Item -ItemType Directory -Path $Out -Force | Out-Null
$RunLog = Join-Path $Out '00-run-log.txt'

function Step($t) { Write-Host "`n>> $t" -ForegroundColor Cyan; Add-Content $RunLog ">> $t" }
function Note($t) { Write-Host "   $t"; Add-Content $RunLog "   $t" }
function Warn($t) { Write-Host "   [!] $t" -ForegroundColor Yellow; Add-Content $RunLog "   [!] $t" }
function Has($c) { [bool](Get-Command $c -ErrorAction SilentlyContinue) }
function SaveObj([string]$File, $Obj) {
  $p = Join-Path $Out $File
  if (-not $Obj) { Set-Content $p '(nothing returned - empty or no access)' -Encoding utf8 }
  elseif ($File -like '*.csv')  { $Obj | Export-Csv -Path $p -NoTypeInformation -Encoding utf8 }
  elseif ($File -like '*.json') { $Obj | ConvertTo-Json -Depth 40 | Set-Content $p -Encoding utf8 }
  else { $Obj | Format-Table -AutoSize -Wrap | Out-String -Width 500 | Set-Content $p -Encoding utf8 }
  Note "saved $File"
}
function Token($resource) {
  $t = az account get-access-token --resource $resource --query accessToken -o tsv 2>$null
  if (-not $t) { Warn "Could not get a token for $resource" }
  return $t
}
function Rest([string]$Url, [string]$Tok, [string]$Method = 'GET', $Body = $null) {
  # Returns .value items (following nextLink pages) or the raw object. Never throws.
  $items = @(); $next = $Url; $guard = 0
  while ($next -and $guard -lt 50) {
    $guard++
    try {
      $irm = @{ Uri = $next; Headers = @{ Authorization = "Bearer $Tok" }; Method = $Method; ContentType = 'application/json'; ErrorAction = 'Stop' }
      if ($Body) { $irm.Body = ($Body | ConvertTo-Json -Depth 10 -Compress) }
      $r = Invoke-RestMethod @irm
    } catch { Warn "REST failed: $($next.Split('?')[0]) - $($_.Exception.Message)"; break }
    if ($null -ne $r.value) { $items += $r.value; $next = $r.nextLink } else { return $r }
  }
  return $items
}
function Short($id) { if ($id) { ($id -split '/') | Select-Object -Last 1 } }
function Enc($s) { [uri]::EscapeDataString($s) }

# ------------------------------------------------------------------ tokens
Step 'Signing in (uses your existing az login)'
az account set --subscription $Subscription
$armTok   = Token 'https://management.azure.com/'
$adoTok   = Token '499b84ac-1321-427f-aa17-267ca6975798'     # Azure DevOps
$graphTok = Token 'https://graph.microsoft.com/'
$kvTok    = Token 'https://vault.azure.net'

# Resolve Entra object IDs to names (users, groups, apps)
$nameCache = @{}
function Resolve-Ids([string[]]$Ids) {
  $todo = @($Ids | Where-Object { $_ -and -not $nameCache.ContainsKey($_) } | Sort-Object -Unique)
  for ($i = 0; $i -lt $todo.Count; $i += 900) {
    $chunk = $todo[$i..([math]::Min($i + 899, $todo.Count - 1))]
    $r = Rest 'https://graph.microsoft.com/v1.0/directoryObjects/getByIds' $graphTok 'POST' @{ ids = $chunk }
    foreach ($o in @($r)) {
      $n = if ($o.userPrincipalName) { $o.userPrincipalName } elseif ($o.appId) { "$($o.displayName) (app)" } else { "$($o.displayName) (group)" }
      $nameCache[$o.id] = $n
    }
    foreach ($id in $chunk) { if (-not $nameCache.ContainsKey($id)) { $nameCache[$id] = "$id (deleted or unknown)" } }
  }
}
function NameOf($id) { if ($nameCache.ContainsKey($id)) { $nameCache[$id] } else { $id } }

# =================================================================== 1. AZURE DEVOPS (whole org)
Step 'Azure DevOps: projects, repos, pipelines'
$projects = Rest "$Org/_apis/projects?api-version=7.1&`$top=500" $adoTok
SaveObj '10-ado-projects.txt' ($projects | Select-Object name, state, visibility, lastUpdateTime, description)

$repoRows = @(); $defRows = @(); $buildRows = @(); $relDefRows = @(); $relRows = @(); $epRows = @(); $epUse = @(); $wikiRows = @()
foreach ($p in $projects) {
  $pn = Enc $p.name
  foreach ($r in (Rest "$Org/$pn/_apis/git/repositories?api-version=7.1" $adoTok)) {
    $last = Rest "$Org/$pn/_apis/git/repositories/$($r.id)/commits?api-version=7.1&searchCriteria.`$top=1" $adoTok
    $repoRows += [pscustomobject]@{ Project=$p.name; Repo=$r.name; DefaultBranch=$r.defaultBranch; SizeMB=[math]::Round($r.size/1MB,1)
      LastCommit=@($last)[0].committer.date; LastCommitBy=@($last)[0].committer.name; Disabled=$r.isDisabled }
  }
  foreach ($d in (Rest "$Org/$pn/_apis/build/definitions?api-version=7.1&includeAllProperties=true" $adoTok)) {
    $defRows += [pscustomobject]@{ Project=$p.name; Pipeline=$d.name; Folder=$d.path; Repo=$d.repository.name; RepoType=$d.repository.type
      Yaml=$d.process.yamlFilename; Pool=$d.queue.name; Enabled=$d.queueStatus; Created=$d.createdDate }
  }
  foreach ($b in (Rest "$Org/$pn/_apis/build/builds?api-version=7.1&`$top=$HistoryTop&queryOrder=finishTimeDescending" $adoTok)) {
    $buildRows += [pscustomobject]@{ Project=$p.name; Pipeline=$b.definition.name; Branch=$b.sourceBranch; Result=$b.result; Finished=$b.finishTime; By=$b.requestedFor.displayName }
  }
  foreach ($rd in (Rest "$Vsrm/$pn/_apis/release/definitions?api-version=7.1&`$expand=environments" $adoTok)) {
    foreach ($e in $rd.environments) {
      $tasks = @($e.deployPhases.workflowTasks | Where-Object enabled | ForEach-Object { $_.name }) -join ' | '
      $relDefRows += [pscustomobject]@{ Project=$p.name; Release=$rd.name; Stage=$e.name; Tasks=$tasks }
    }
  }
  foreach ($dep in (Rest "$Vsrm/$pn/_apis/release/deployments?api-version=7.1&`$top=$HistoryTop" $adoTok)) {
    $relRows += [pscustomobject]@{ Project=$p.name; Release=$dep.releaseDefinition.name; Stage=$dep.releaseEnvironment.name; Status=$dep.deploymentStatus; Completed=$dep.completedOn; By=$dep.requestedFor.displayName }
  }
  foreach ($ep in (Rest "$Org/$pn/_apis/serviceendpoint/endpoints?api-version=7.1-preview.4" $adoTok)) {
    $epRows += [pscustomobject]@{ Project=$p.name; Name=$ep.name; Type=$ep.type; Auth=$ep.authorization.scheme; Url=$ep.url
      Username=$ep.authorization.parameters.username; CreatedBy=$ep.createdBy.displayName; Shared=$ep.isShared; Id=$ep.id }
    $hist = Rest "$Org/$pn/_apis/serviceendpoint/$($ep.id)/executionhistory?api-version=7.1-preview.1&top=$HistoryTop" $adoTok
    foreach ($h in $hist) {
      $epUse += [pscustomobject]@{ Project=$p.name; Connection=$ep.name; Type=$ep.type; UsedBy=$h.data.definition.name; Kind=$h.data.planType
        Started=$h.data.startTime; Result=$h.data.result; Owner=$h.data.owner.name }
    }
  }
  foreach ($w in (Rest "$Org/$pn/_apis/wiki/wikis?api-version=7.1" $adoTok)) {
    $tree = Rest "$Org/$pn/_apis/wiki/wikis/$($w.id)/pages?api-version=7.1&recursionLevel=full" $adoTok
    $stack = @($tree)
    while ($stack.Count) {
      $node = $stack[0]; $stack = @($stack | Select-Object -Skip 1)
      if ($node.path) { $wikiRows += [pscustomobject]@{ Project=$p.name; Wiki=$w.name; Path=$node.path; WikiId=$w.id } }
      if ($node.subPages) { $stack += $node.subPages }
    }
  }
  Note "$($p.name): done"
}
SaveObj '11-ado-repos-all-projects.txt' ($repoRows | Sort-Object Project, Repo)
SaveObj '12-ado-pipelines-all-projects.csv' ($defRows | Sort-Object Project, Pipeline)
SaveObj '13-ado-recent-builds.csv' $buildRows
SaveObj '14-ado-classic-release-definitions.csv' $relDefRows
SaveObj '15-ado-recent-releases.csv' $relRows
SaveObj '16-ado-service-connections-all-projects.txt' ($epRows | Select-Object Project, Name, Type, Auth, Url, Username, CreatedBy, Shared)
SaveObj '17-ado-service-connection-usage.csv' $epUse
SaveObj '17-ado-service-connection-usage-summary.txt' ($epUse | Group-Object Connection, UsedBy | ForEach-Object {
  $f = $_.Group[0]; [pscustomobject]@{ Connection=$f.Connection; Type=$f.Type; UsedBy=$f.UsedBy; Kind=$f.Kind; Runs=$_.Count
    LastUsed=($_.Group | Sort-Object Started -Descending | Select-Object -First 1).Started } } | Sort-Object Connection, UsedBy)

Step 'Azure DevOps: agent pools - which pipelines run where'
$poolRows = @(); $jobRows = @()
foreach ($pl in (Rest "$Org/_apis/distributedtask/pools?api-version=7.1" $adoTok)) {
  if ($pl.isHosted) { continue }
  foreach ($a in (Rest "$Org/_apis/distributedtask/pools/$($pl.id)/agents?api-version=7.1&includeCapabilities=true" $adoTok)) {
    $c = $a.systemCapabilities
    $poolRows += [pscustomobject]@{ Pool=$pl.name; Agent=$a.name; Status=$a.status; Enabled=$a.enabled; Version=$a.version
      OS=$c.'Agent.OS'; Computer=$c.'Agent.ComputerName'; Created=$a.createdOn }
  }
  foreach ($j in (Rest "$Org/_apis/distributedtask/pools/$($pl.id)/jobrequests?api-version=7.1&`$top=$HistoryTop" $adoTok)) {
    $jobRows += [pscustomobject]@{ Pool=$pl.name; Pipeline=$j.definition.name; Owner=$j.owner.name; Agent=$j.reservedAgent.name; Result=$j.result; Finished=$j.finishTime }
  }
}
SaveObj '18-ado-self-hosted-agents.txt' $poolRows
SaveObj '18-ado-agent-pool-usage.txt' ($jobRows | Group-Object Pool, Pipeline | ForEach-Object {
  [pscustomobject]@{ Pool=$_.Group[0].Pool; Pipeline=$_.Group[0].Pipeline; Jobs=$_.Count; LastRun=($_.Group | Sort-Object Finished -Descending | Select-Object -First 1).Finished } } | Sort-Object Pool, Pipeline)

Step 'Azure DevOps: users, licences, organisation admins'
$ents = Rest "$Vsaex/_apis/userentitlements?api-version=7.1-preview.3&`$top=1000" $adoTok
$entList = if ($ents.members) { $ents.members } elseif ($ents.items) { $ents.items } else { $ents }
SaveObj '19-ado-users-licences.txt' ($entList | Select-Object @{n='User';e={$_.user.displayName}}, @{n='Account';e={$_.user.principalName}},
  @{n='Licence';e={$_.accessLevel.licenseDisplayName}}, @{n='LastAccess';e={$_.lastAccessedDate}}, @{n='Status';e={$_.accessLevel.status}} | Sort-Object User)
$orgGroups = (az devops security group list --scope organization --organization $Org -o json 2>$null | ConvertFrom-Json).graphGroups
$adminRows = foreach ($g in ($orgGroups | Where-Object { $_.displayName -in 'Project Collection Administrators','Project Collection Build Administrators','Project Collection Service Accounts' })) {
  $m = az devops security group membership list --id $g.descriptor --organization $Org -o json 2>$null | ConvertFrom-Json
  foreach ($k in $m.PSObject.Properties) { [pscustomobject]@{ Group=$g.displayName; Member=$k.Value.displayName; Account=$k.Value.principalName; Kind=$k.Value.subjectKind } }
}
SaveObj '19-ado-organisation-admins.txt' $adminRows

Step 'Azure DevOps: wiki pages'
SaveObj '19-ado-wiki-pages.txt' ($wikiRows | Select-Object Project, Wiki, Path)
$wikiDir = Join-Path $Out '19-wiki-content'
New-Item -ItemType Directory -Path $wikiDir -Force | Out-Null
$wikiHits = $wikiRows | Where-Object { $_.Project -eq 'Platform' -or $_.Path -match 'aks|kube|k8s|terraform|helm|devops|platform|deploy|release|runbook|azure' }
foreach ($w in ($wikiHits | Select-Object -First 200)) {
  $pg = Rest "$Org/$(Enc $w.Project)/_apis/wiki/wikis/$($w.WikiId)/pages?api-version=7.1&includeContent=true&path=$(Enc $w.Path)" $adoTok
  if ($pg.content) { Set-Content (Join-Path $wikiDir ((($w.Project + $w.Path) -replace '[^\w\-]', '_') + '.md')) $pg.content -Encoding utf8 }
}
Note "wiki pages saved: $(@(Get-ChildItem $wikiDir).Count)"

# =================================================================== 2. AZURE (whole subscription)
Step 'Azure: all resources (ignores az default resource group)'
$sub = "$Arm/subscriptions/$Subscription"
SaveObj '20-azure-resource-groups.txt' ((Rest "$sub/resourcegroups?api-version=2021-04-01" $armTok) | Select-Object name, location)
$res = Rest "$sub/resources?api-version=2021-04-01" $armTok
SaveObj '20-azure-resources.csv' ($res | Select-Object @{n='ResourceGroup';e={($_.id -split '/')[4]}}, type, name, location, @{n='Sku';e={$_.sku.name}} | Sort-Object ResourceGroup, type, name)
SaveObj '20-azure-resource-summary.txt' ($res | Group-Object { ($_.id -split '/')[4] }, type | ForEach-Object { [pscustomobject]@{ ResourceGroup=($_.Group[0].id -split '/')[4]; Type=$_.Group[0].type; Count=$_.Count } } | Sort-Object ResourceGroup, Type)

Step 'Azure: alerts and who receives them'
$ags = Rest "$sub/providers/Microsoft.Insights/actionGroups?api-version=2023-01-01" $armTok
$agRows = foreach ($g in $ags) {
  $pr = $g.properties
  [pscustomobject]@{ ActionGroup=$g.name; Enabled=$pr.enabled
    Emails=(@($pr.emailReceivers | ForEach-Object { $_.emailAddress }) -join '; ')
    SMS=(@($pr.smsReceivers | ForEach-Object { "$($_.countryCode) $($_.phoneNumber)" }) -join '; ')
    ArmRoles=(@($pr.armRoleReceivers | ForEach-Object { $_.name }) -join '; ')
    LogicApps=(@($pr.logicAppReceivers | ForEach-Object { Short $_.resourceId }) -join '; ')
    Webhooks=(@($pr.webhookReceivers | ForEach-Object { $_.name }) -join '; ') }
}
SaveObj '21-azure-action-groups.txt' $agRows
$alertRows = @()
foreach ($a in (Rest "$sub/providers/Microsoft.Insights/metricAlerts?api-version=2018-03-01" $armTok)) {
  $alertRows += [pscustomobject]@{ Kind='Metric'; Name=$a.name; Enabled=$a.properties.enabled; Severity=$a.properties.severity
    Target=(@($a.properties.scopes | ForEach-Object { Short $_ }) -join ','); ActionGroups=(@($a.properties.actions | ForEach-Object { Short $_.actionGroupId }) -join ', ') }
}
foreach ($a in (Rest "$sub/providers/Microsoft.Insights/scheduledQueryRules?api-version=2023-03-15-preview" $armTok)) {
  $alertRows += [pscustomobject]@{ Kind='Log query'; Name=$a.name; Enabled=$a.properties.enabled; Severity=$a.properties.severity
    Target=(@($a.properties.scopes | ForEach-Object { Short $_ }) -join ','); ActionGroups=(@($a.properties.actions.actionGroups | ForEach-Object { Short $_ }) -join ', ') }
}
foreach ($a in (Rest "$sub/providers/Microsoft.Insights/activityLogAlerts?api-version=2020-10-01" $armTok)) {
  $alertRows += [pscustomobject]@{ Kind='Activity log'; Name=$a.name; Enabled=$a.properties.enabled; Severity=''
    Target=(@($a.properties.scopes | ForEach-Object { Short $_ }) -join ','); ActionGroups=(@($a.properties.actions.actionGroups | ForEach-Object { Short $_.actionGroupId }) -join ', ') }
}
SaveObj '21-azure-alert-rules.txt' $alertRows

Step 'Azure: Logic Apps and API connections (who gets emailed, whose account sends)'
$laRows = @()
function Walk-Actions($actions, $wf) {
  if (-not $actions) { return }
  foreach ($prop in $actions.PSObject.Properties) {
    $a = $prop.Value; $b = $a.inputs.body
    if ($b.To -or $b.Subject) { $script:laRows += [pscustomobject]@{ LogicApp=$wf; Action=$prop.Name; To=$b.To; Cc=$b.CC; Subject=$b.Subject } }
    Walk-Actions $a.actions $wf
    if ($a.else) { Walk-Actions $a.else.actions $wf }
    if ($a.cases) { foreach ($c in $a.cases.PSObject.Properties) { Walk-Actions $c.Value.actions $wf } }
  }
}
$wfs = Rest "$sub/providers/Microsoft.Logic/workflows?api-version=2019-05-01" $armTok
foreach ($w in $wfs) {
  $trig = ($w.properties.definition.triggers.PSObject.Properties | ForEach-Object { "$($_.Name) ($($_.Value.type) $($_.Value.recurrence.frequency) $($_.Value.recurrence.interval))" }) -join '; '
  $laRows += [pscustomobject]@{ LogicApp=$w.name; Action='(trigger)'; To=''; Cc=''; Subject="State: $($w.properties.state); $trig" }
  Walk-Actions $w.properties.definition.actions $w.name
}
SaveObj '22-azure-logic-apps.txt' $laRows
SaveObj '22-azure-logic-apps.json' ($wfs | Select-Object name, @{n='state';e={$_.properties.state}}, @{n='definition';e={$_.properties.definition}})
$conns = Rest "$sub/providers/Microsoft.Web/connections?api-version=2016-06-01" $armTok
SaveObj '23-azure-api-connections.txt' ($conns | Select-Object name, @{n='ResourceGroup';e={($_.id -split '/')[4]}}, @{n='Api';e={$_.properties.api.name}},
  @{n='SignedInAs';e={$_.properties.displayName}}, @{n='Status';e={($_.properties.statuses | ForEach-Object { $_.status }) -join ','}})

Step 'Azure: Key Vaults - who has access, which secrets exist (names and expiry only)'
$roleDefs = @{}
foreach ($d in (Rest "$sub/providers/Microsoft.Authorization/roleDefinitions?api-version=2022-04-01" $armTok)) { $roleDefs[$d.name] = $d.properties.roleName }
$kvs = Rest "$sub/providers/Microsoft.KeyVault/vaults?api-version=2023-07-01" $armTok
$kvAccess = @(); $kvSecrets = @(); $kvSummary = @()
foreach ($v in $kvs) {
  $pr = $v.properties
  $kvSummary += [pscustomobject]@{ Vault=$v.name; ResourceGroup=($v.id -split '/')[4]; RbacMode=$pr.enableRbacAuthorization; PublicAccess=$pr.publicNetworkAccess
    SoftDelete=$pr.enableSoftDelete; PurgeProtection=$pr.enablePurgeProtection; AccessPolicies=@($pr.accessPolicies).Count }
  $ras = Rest "$Arm$($v.id)/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01" $armTok
  Resolve-Ids (@($pr.accessPolicies | ForEach-Object { $_.objectId }) + @($ras | ForEach-Object { $_.properties.principalId }))
  foreach ($ap in $pr.accessPolicies) {
    $kvAccess += [pscustomobject]@{ Vault=$v.name; Via='Access policy'; Who=(NameOf $ap.objectId); Rights=('secrets: ' + ($ap.permissions.secrets -join ',')) }
  }
  foreach ($ra in $ras) {
    $kvAccess += [pscustomobject]@{ Vault=$v.name; Via='RBAC'; Who=(NameOf $ra.properties.principalId); Rights=$roleDefs[(Short $ra.properties.roleDefinitionId)] }
  }
  $secrets = Rest "https://$($v.name).vault.azure.net/secrets?api-version=7.4" $kvTok
  foreach ($s in $secrets) {
    $exp = if ($s.attributes.exp) { [DateTimeOffset]::FromUnixTimeSeconds($s.attributes.exp).UtcDateTime.ToString('yyyy-MM-dd') } else { 'never' }
    $kvSecrets += [pscustomobject]@{ Vault=$v.name; Secret=(Short $s.id); Enabled=$s.attributes.enabled; Expires=$exp
      Updated=[DateTimeOffset]::FromUnixTimeSeconds($s.attributes.updated).UtcDateTime.ToString('yyyy-MM-dd') }
  }
  if (-not $secrets) { Warn "Could not list secret names in $($v.name) (needs Key Vault Secrets User/Reader or an access policy with List)" }
}
SaveObj '24-azure-keyvaults.txt' $kvSummary
SaveObj '24-azure-keyvault-access.txt' ($kvAccess | Sort-Object Vault, Via, Who)
SaveObj '24-azure-keyvault-secret-names.txt' ($kvSecrets | Sort-Object Vault, Secret)

# =================================================================== 3. KUBERNETES
if (-not $SkipKubernetes -and (Has kubectl)) {
  Step 'Kubernetes: how apps were deployed'
  $ctx = kubectl config current-context
  Note "kubectl context: $ctx"
  $wl = @()
  $wl += (kubectl get deploy -A -o json | ConvertFrom-Json).items
  $wl += (kubectl get sts -A -o json | ConvertFrom-Json).items
  $wl += (kubectl get cronjob -A -o json | ConvertFrom-Json).items
  $depRows = foreach ($w in $wl) {
    $ps = if ($w.kind -eq 'CronJob') { $w.spec.jobTemplate.spec.template.spec } else { $w.spec.template.spec }
    [pscustomobject]@{ Namespace=$w.metadata.namespace; Kind=$w.kind; Name=$w.metadata.name
      DeployedBy=(@($w.metadata.managedFields | Where-Object { $_.operation -in 'Apply','Update' -and -not $_.subresource } | ForEach-Object { $_.manager } | Sort-Object -Unique) -join ', ')
      LastChange=(@($w.metadata.managedFields | ForEach-Object { $_.time } | Sort-Object -Descending) | Select-Object -First 1)
      HelmRelease=$w.metadata.annotations.'meta.helm.sh/release-name'; ManagedBy=$w.metadata.labels.'app.kubernetes.io/managed-by'
      ImagePullSecrets=(@($ps.imagePullSecrets | ForEach-Object { $_.name }) -join ', ')
      ServiceAccount=$ps.serviceAccountName }
  }
  SaveObj '30-k8s-deployed-by.csv' ($depRows | Sort-Object Namespace, Name)

  $helm = kubectl get secrets -A --field-selector type=helm.sh/release.v1 --no-headers 2>$null
  SaveObj '31-k8s-helm-releases.txt' (@($helm) | Where-Object { $_ } | ForEach-Object {
    $f = $_ -split '\s+'; if ($f[1] -match '^sh\.helm\.release\.v1\.(.+)\.v(\d+)$') { [pscustomobject]@{ Namespace=$f[0]; Release=$Matches[1]; Revision=[int]$Matches[2]; Age=$f[-1] } } } |
    Group-Object Namespace, Release | ForEach-Object { $_.Group | Sort-Object Revision -Descending | Select-Object -First 1 } | Sort-Object Namespace, Release)

  Step 'Kubernetes: secrets, Key Vault mappings, certificates'
  $sec = kubectl get secrets -A --no-headers 2>$null      # table only - secret data is never requested
  $secRows = @($sec) | Where-Object { $_ } | ForEach-Object { $f = $_ -split '\s+'; [pscustomobject]@{ Namespace=$f[0]; Name=$f[1]; Type=$f[2] } }
  SaveObj '32-k8s-secret-types.txt' ($secRows | Group-Object Namespace, Type | ForEach-Object { [pscustomobject]@{ Namespace=$_.Group[0].Namespace; Type=$_.Group[0].Type; Count=$_.Count } } | Sort-Object Namespace, Type)
  SaveObj '32-k8s-registry-secrets.txt' ($secRows | Where-Object { $_.Type -match 'dockerconfigjson|dockercfg' })

  $spc = (kubectl get secretproviderclass -A -o json 2>$null | ConvertFrom-Json).items
  SaveObj '33-k8s-keyvault-mappings.txt' ($spc | Select-Object @{n='Namespace';e={$_.metadata.namespace}}, @{n='Name';e={$_.metadata.name}},
    @{n='KeyVault';e={$_.spec.parameters.keyvaultName}}, @{n='Identity';e={$_.spec.parameters.userAssignedIdentityID}},
    @{n='Objects';e={ ((($_.spec.parameters.objects | Out-String) -split "`n" | Select-String 'objectName:\s*(\S+)' | ForEach-Object { $_.Matches[0].Groups[1].Value }) -join ', ') }})

  $certs = (kubectl get certificates.cert-manager.io -A -o json 2>$null | ConvertFrom-Json).items
  SaveObj '34-k8s-certificates.txt' ($certs | Select-Object @{n='Namespace';e={$_.metadata.namespace}}, @{n='Name';e={$_.metadata.name}},
    @{n='Hosts';e={$_.spec.dnsNames -join ', '}}, @{n='Issuer';e={$_.spec.issuerRef.name}},
    @{n='Ready';e={($_.status.conditions | Where-Object type -eq 'Ready').status}}, @{n='Expires';e={$_.status.notAfter}}, @{n='RenewsAt';e={$_.status.renewalTime}} | Sort-Object Expires)
  Set-Content (Join-Path $Out '34-k8s-cert-challenges.txt') (kubectl get challenges.acme.cert-manager.io -A -o wide 2>&1 | Out-String -Width 400) -Encoding utf8
  $ci = (kubectl get clusterissuers -o json 2>$null | ConvertFrom-Json).items
  SaveObj '35-k8s-cluster-issuers.txt' ($ci | Select-Object @{n='Issuer';e={$_.metadata.name}}, @{n='ContactEmail';e={$_.spec.acme.email}}, @{n='Server';e={$_.spec.acme.server}},
    @{n='Ready';e={($_.status.conditions | Where-Object type -eq 'Ready').status}})

  Step 'Kubernetes: who has cluster-admin'
  $crb = (kubectl get clusterrolebindings -o json | ConvertFrom-Json).items | Where-Object { $_.roleRef.name -eq 'cluster-admin' }
  $ids = @($crb.subjects | Where-Object { $_.kind -in 'User','Group' -and $_.name -match '^[0-9a-f-]{36}$' } | ForEach-Object { $_.name })
  Resolve-Ids $ids
  SaveObj '36-k8s-cluster-admins.txt' $(foreach ($b in $crb) { foreach ($s in $b.subjects) {
    [pscustomobject]@{ Binding=$b.metadata.name; Kind=$s.kind; Subject=$s.name; Namespace=$s.namespace; Resolved=(NameOf $s.name) } } })
} else { Warn 'Skipping Kubernetes (kubectl not found or -SkipKubernetes)' }

# =================================================================== PACKAGE
Step 'Packaging'
@"
AKS operations map - collected $(Get-Date -f 'yyyy-MM-dd HH:mm') by $env:USERNAME
Read-only. No secret values were read: Key Vault and Kubernetes secrets are listed by name and type only.
"@ | Set-Content (Join-Path $Out 'README.txt') -Encoding utf8
Compress-Archive -Path "$Out\*" -DestinationPath "$Out.zip" -Force
Write-Host "`nDone. Upload this file to Claude:`n  $Out.zip" -ForegroundColor Green

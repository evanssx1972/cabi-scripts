<#
.SYNOPSIS
  READ-ONLY discovery of the CABI AKS platform: Azure DevOps, Terraform code, Azure resources, Kubernetes.
  Makes NO changes to Azure, Azure DevOps or the cluster.

.DESCRIPTION
  Creates C:\scripts\aks-map-<date>\ with numbered text/CSV/JSON files, plus a .zip of it.
  Upload the .zip to Claude to build the environment map and handbook.

  What it collects:
    10-19  Azure DevOps: repos, pipelines, latest run of each pipeline (stages, tasks, full task logs),
           service connections, agent pools, variable groups (names only), environments,
           branch policies, who is in the key security groups
    20-29  Terraform code (shallow clone of the platform repos, .git removed) + inventory
    30     Terraform state files (needs Storage Blob Data Reader)
    40-49  Azure: resource groups, every resource, AKS cluster + node pools, networking, DNS, ACR, Key Vault
    50-59  Kubernetes: nodes, namespaces, workloads, storage, ingress, Helm, CRDs, RBAC, app security contexts

  Prereqs: az login (WIRE Project), azure-devops extension, git, kubectl pointed at aks-production.
           helm optional.

.EXAMPLE
  cd C:\scripts
  .\Map-AksEnvironment.ps1
  .\Map-AksEnvironment.ps1 -SkipKubernetes
#>
param(
  [string]$Org            = 'https://dev.azure.com/CABIADS',
  [string]$Project        = 'Platform',
  [string]$Subscription   = '5fe68b07-2c76-43d6-82e7-cf27c270d878',   # WIRE Project
  [string]$AksRg          = 'production-aks',
  [string]$AksName        = 'aks-production',
  [string]$StateAccount   = 'tfstatestoragecabi',
  [string]$StateContainer = 'tf-state',
  [string[]]$CodeRepos    = @('Platform-AKS', 'Platform-Build', 'Azdevops-agent'),
  [string]$OutRoot        = 'C:\scripts',
  [switch]$SkipCode,
  [switch]$SkipKubernetes
)

$stamp = Get-Date -f yyyyMMdd-HHmm
$Out   = Join-Path $OutRoot "aks-map-$stamp"
New-Item -ItemType Directory -Path $Out -Force | Out-Null
$RunLog = Join-Path $Out '00-run-log.txt'

function Step($t) { Write-Host "`n>> $t" -ForegroundColor Cyan; Add-Content $RunLog ">> $t" }
function Note($t) { Write-Host "   $t"; Add-Content $RunLog "   $t" }
function Warn($t) { Write-Host "   [!] $t" -ForegroundColor Yellow; Add-Content $RunLog "   [!] $t" }
function Save([string]$File, [scriptblock]$Cmd) {
  try { $r = & $Cmd 2>&1 | Out-String -Width 500 } catch { $r = "ERROR: $_" }
  Set-Content -Path (Join-Path $Out $File) -Value $r -Encoding utf8
  Note "saved $File"
}
function SaveObj([string]$File, $Obj) {
  $p = Join-Path $Out $File
  if ($File -like '*.csv') { $Obj | Export-Csv -Path $p -NoTypeInformation -Encoding utf8 }
  elseif ($File -like '*.json') { $Obj | ConvertTo-Json -Depth 30 | Set-Content $p -Encoding utf8 }
  else { $Obj | Format-Table -AutoSize -Wrap | Out-String -Width 500 | Set-Content $p -Encoding utf8 }
  Note "saved $File"
}
function AzJson {
  $o = & az @args -o json 2>$null
  if ($LASTEXITCODE -eq 0 -and $o) { return (($o -join "`n") | ConvertFrom-Json) }
  return $null
}
function TagText($t) { if ($t) { ($t.PSObject.Properties | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join '; ' } }
function SafeName($s) { ($s -replace '[^\w\-\.]', '_') }
function Has($cmd) { [bool](Get-Command $cmd -ErrorAction SilentlyContinue) }

# =================================================================== CONTEXT
Step 'Context'
az account set --subscription $Subscription
az devops configure --defaults organization=$Org project=$Project | Out-Null
Save '01-context.txt' {
  "Run by $env:USERNAME on $env:COMPUTERNAME at $(Get-Date -f 'yyyy-MM-dd HH:mm')"
  az account show -o table
  if (Has kubectl)   { 'kubectl context:'; kubectl config current-context; kubectl version 2>&1 }
  if (Has terraform) { terraform version }
  if (Has helm)      { helm version }
  if (Has git)       { git --version }
}

# =================================================================== AZURE DEVOPS
Step 'Azure DevOps: repos and pipelines'
$repos = AzJson repos list --detect false
SaveObj '10-ado-repos.txt' ($repos | Select-Object name, defaultBranch, @{n='SizeMB';e={[math]::Round($_.size/1MB,1)}}, webUrl)

$pipes = AzJson pipelines list --detect false
$pipeDetail = foreach ($p in $pipes) { AzJson pipelines show --id $p.id --detect false }
SaveObj '11-ado-pipelines.txt' ($pipeDetail | Select-Object id, name,
  @{n='Repo';e={$_.repository.name}}, @{n='YamlFile';e={$_.process.yamlFilename}},
  @{n='DefaultBranch';e={$_.repository.defaultBranch}}, @{n='AgentPool';e={$_.queue.name}})
SaveObj '11-ado-pipelines.json' $pipeDetail

$runs = AzJson pipelines runs list --top 100 --detect false
SaveObj '12-ado-run-history.txt' ($runs | Select-Object id, @{n='Pipeline';e={$_.definition.name}}, sourceBranch, reason, result, finishTime, @{n='By';e={$_.requestedFor.displayName}})

Step 'Azure DevOps: latest run of each pipeline (stages, tasks, logs)'
foreach ($p in $pipes) {
  $run = AzJson pipelines runs list --pipeline-ids $p.id --top 1 --detect false | Select-Object -First 1
  if (-not $run) { Warn "No runs for $($p.name)"; continue }
  $dir = Join-Path $Out ("13-run-logs\" + (SafeName $p.name))
  New-Item -ItemType Directory -Path $dir -Force | Out-Null
  $tl = AzJson devops invoke --area build --resource timeline --route-parameters project=$Project buildId=$($run.id) --api-version 7.1 --detect false
  $recs = $tl.records | Sort-Object startTime, order
  $recs | Select-Object type, name, order, result, startTime, finishTime |
    Format-Table -AutoSize | Out-String -Width 400 |
    Set-Content (Join-Path $dir "00-timeline-run-$($run.id)-$(SafeName $run.sourceBranch).txt") -Encoding utf8
  $i = 0
  foreach ($r in ($recs | Where-Object { $_.type -eq 'Task' -and $_.log })) {
    $i++
    $lg = AzJson devops invoke --area build --resource logs --route-parameters project=$Project buildId=$($run.id) logId=$($r.log.id) --api-version 7.1 --detect false
    $text = if ($lg.value) { $lg.value -join "`n" } else { '(log not available)' }
    Set-Content (Join-Path $dir ('{0:D2}-{1}.log' -f $i, (SafeName $r.name))) -Value $text -Encoding utf8
  }
  Note "$($p.name): run $($run.id) on $($run.sourceBranch), $i task logs"
}

Step 'Azure DevOps: connections, agents, variables, environments, policies, people'
$eps = AzJson devops service-endpoint list --detect false
SaveObj '14-ado-service-connections.txt' ($eps | Select-Object name, type,
  @{n='Auth';e={$_.authorization.scheme}}, @{n='Target';e={ if ($_.data.subscriptionName) { $_.data.subscriptionName } else { $_.url } }},
  @{n='AppId';e={$_.authorization.parameters.serviceprincipalid}}, @{n='CreatedBy';e={$_.createdBy.displayName}}, isShared, isReady)
Note 'Service connection approvals/checks are not exposed to the CLI: check them in Project settings -> Service connections -> (connection) -> Approvals and checks.'

$pools = AzJson pipelines pool list --detect false
$agentRows = foreach ($pl in $pools) {
  $agents = if (-not $pl.isHosted) { AzJson pipelines agent list --pool-id $pl.id --detect false }
  if ($agents) {
    foreach ($a in $agents) { [pscustomobject]@{ Pool=$pl.name; Hosted=$pl.isHosted; Agent=$a.name; Status=$a.status; Enabled=$a.enabled; Version=$a.version } }
  } else { [pscustomobject]@{ Pool=$pl.name; Hosted=$pl.isHosted; Agent=''; Status=''; Enabled=''; Version='' } }
}
SaveObj '15-ado-agent-pools.txt' $agentRows

$vgs = AzJson pipelines variable-group list --detect false
$vgRows = foreach ($g in $vgs) {
  foreach ($v in $g.variables.PSObject.Properties) {
    [pscustomobject]@{ Group=$g.name; Type=$g.type; Variable=$v.Name; Secret=[bool]$v.Value.isSecret; KeyVault=$g.providerData.vault }
  }
}
SaveObj '16-ado-variable-groups.txt' $vgRows      # names only - values are never collected

$envs = (AzJson devops invoke --area distributedtask --resource environments --route-parameters project=$Project --api-version 7.1 --detect false).value
SaveObj '17-ado-environments.txt' ($envs | Select-Object id, name, description, createdOn)

$pol = AzJson repos policy list --detect false
$repoName = @{}; foreach ($r in $repos) { $repoName[$r.id] = $r.name }
SaveObj '18-ado-branch-policies.txt' $(foreach ($x in $pol) {
  foreach ($s in $x.settings.scope) {
    [pscustomobject]@{ Policy=$x.type.displayName; Enabled=$x.isEnabled; Blocking=$x.isBlocking
      Repo= if ($s.repositoryId) { $repoName[$s.repositoryId] } else { '(all repos)' }; Branch=$s.refName
      Detail= ($x.settings | Select-Object minimumApproverCount, buildDefinitionId, displayName | ConvertTo-Json -Compress) }
  }
})

$groups = (AzJson devops security group list --project $Project --detect false).graphGroups
$memberRows = foreach ($g in ($groups | Where-Object { $_.displayName -in 'Project Administrators','Contributors','Build Administrators','Readers','Endpoint Administrators' })) {
  $m = AzJson devops security group membership list --id $g.descriptor --detect false
  foreach ($k in $m.PSObject.Properties) {
    [pscustomobject]@{ Group=$g.displayName; Member=$k.Value.displayName; Account=$k.Value.principalName; Kind=$k.Value.subjectKind }
  }
}
SaveObj '19-ado-who-has-access.txt' $memberRows

# =================================================================== TERRAFORM CODE
if (-not $SkipCode) {
  Step 'Terraform code (shallow clone, read-only)'
  if (-not (Has git)) { Warn 'git not installed - skipping code. Install with: winget install Git.Git' }
  else {
    $codeDir = Join-Path $Out '20-code'
    New-Item -ItemType Directory -Path $codeDir -Force | Out-Null
    foreach ($name in $CodeRepos) {
      $r = $repos | Where-Object name -eq $name
      if (-not $r) { Warn "Repo $name not found"; continue }
      $dest = Join-Path $codeDir $name
      git clone --depth 1 --quiet $r.remoteUrl $dest 2>&1 | Out-Null
      if (Test-Path $dest) { Remove-Item -Recurse -Force (Join-Path $dest '.git') -ErrorAction SilentlyContinue; Note "cloned $name" }
      else { Warn "Could not clone $name (check you can open it in the browser)" }
    }
    $tf = Get-ChildItem $codeDir -Recurse -File -Include *.tf, *.tfvars -ErrorAction SilentlyContinue
    Save '21-tf-inventory.txt' {
      "== Files =="
      Get-ChildItem $codeDir -Recurse -File | ForEach-Object { $_.FullName.Replace("$codeDir\", '') }
      "`n== Terraform folders (each with a backend = one stack) =="
      $tf | Group-Object DirectoryName | ForEach-Object { $_.Name.Replace("$codeDir\", '') + "  ($($_.Count) files)" }
      "`n== Backends =="
      $tf | Select-String 'backend\s+"|key\s*=' | ForEach-Object { "$($_.Path.Replace("$codeDir\", '')):$($_.LineNumber)  $($_.Line.Trim())" }
      "`n== Providers and versions =="
      $tf | Select-String 'required_version|source\s*=\s*"|version\s*=\s*"' | ForEach-Object { "$($_.Path.Replace("$codeDir\", '')):$($_.LineNumber)  $($_.Line.Trim())" }
      "`n== Modules =="
      $tf | Select-String '^\s*module\s+"' -Context 0, 3 | ForEach-Object { "$($_.Path.Replace("$codeDir\", '')):$($_.LineNumber)  $($_.Line.Trim())  $($_.Context.PostContext -join ' ')" }
      "`n== Resources by folder and type =="
      $tf | Select-String '^\s*(resource|data)\s+"([^"]+)"\s+"([^"]+)"' | ForEach-Object {
        [pscustomobject]@{ Folder = (Split-Path $_.Path -Parent).Replace("$codeDir\", ''); Kind = $_.Matches[0].Groups[1].Value; Type = $_.Matches[0].Groups[2].Value; Name = $_.Matches[0].Groups[3].Value }
      } | Sort-Object Folder, Kind, Type | Format-Table -AutoSize | Out-String -Width 400
      "`n== ignore_changes / lifecycle (possible hidden drift) =="
      $tf | Select-String 'ignore_changes|prevent_destroy|create_before_destroy' | ForEach-Object { "$($_.Path.Replace("$codeDir\", '')):$($_.LineNumber)  $($_.Line.Trim())" }
      "`n== Possible hard-coded secrets (review) =="
      $tf | Select-String '(password|secret|client_secret|access_key|sas_token)\s*=\s*"[^"$]{6,}"' | ForEach-Object { "$($_.Path.Replace("$codeDir\", '')):$($_.LineNumber)" }
    }
  }
}

# =================================================================== TERRAFORM STATE
Step 'Terraform state files'
$blobs = AzJson storage blob list --account-name $StateAccount -c $StateContainer --auth-mode login
if ($blobs) {
  SaveObj '30-tf-state-files.txt' ($blobs | Select-Object name, @{n='LastModified';e={$_.properties.lastModified}},
    @{n='KB';e={[math]::Round($_.properties.contentLength/1KB,1)}}, @{n='Lease';e={$_.properties.lease.state}})
} else { Warn 'Cannot list state files - needs Storage Blob Data Reader on tfstatestoragecabi.' }

# =================================================================== AZURE
Step 'Azure resources'
SaveObj '40-azure-resource-groups.csv' ((AzJson group list) | Select-Object name, location, @{n='tags';e={TagText $_.tags}})
SaveObj '41-azure-resources.csv' ((AzJson resource list) | Select-Object resourceGroup, type, name, location, @{n='sku';e={$_.sku.name}}, @{n='tags';e={TagText $_.tags}} | Sort-Object resourceGroup, type, name)

Step 'AKS cluster'
$aks = AzJson aks show -g $AksRg -n $AksName
if ($aks) {
  SaveObj '42-aks-cluster.json' $aks
  $addons = ($aks.addonProfiles.PSObject.Properties | Where-Object { $_.Value.enabled } | ForEach-Object Name) -join ', '
  SaveObj '42-aks-summary.txt' ([pscustomobject][ordered]@{
    Name = $aks.name; ResourceGroup = $aks.resourceGroup; Location = $aks.location
    KubernetesVersion = $aks.kubernetesVersion; Tier = $aks.sku.tier
    AutoUpgradeChannel = $aks.autoUpgradeProfile.upgradeChannel; NodeOSUpgradeChannel = $aks.autoUpgradeProfile.nodeOSUpgradeChannel
    NodeResourceGroup = $aks.nodeResourceGroup
    PrivateCluster = $aks.apiServerAccessProfile.enablePrivateCluster; AuthorizedIPs = ($aks.apiServerAccessProfile.authorizedIpRanges -join ', ')
    Fqdn = $aks.fqdn; PrivateFqdn = $aks.privateFqdn
    NetworkPlugin = $aks.networkProfile.networkPlugin; PluginMode = $aks.networkProfile.networkPluginMode
    NetworkPolicy = $aks.networkProfile.networkPolicy; Outbound = $aks.networkProfile.outboundType
    ServiceCidr = $aks.networkProfile.serviceCidr; PodCidr = $aks.networkProfile.podCidr; LoadBalancerSku = $aks.networkProfile.loadBalancerSku
    EntraIntegration = $aks.aadProfile.managed; AzureRBAC = $aks.aadProfile.enableAzureRbac; LocalAccountsDisabled = $aks.disableLocalAccounts
    OIDCIssuer = $aks.oidcIssuerProfile.enabled; WorkloadIdentity = $aks.securityProfile.workloadIdentity.enabled
    Identity = $aks.identity.type; WebAppRouting = $aks.ingressProfile.webAppRouting.enabled
    DiskCSI = $aks.storageProfile.diskCsiDriver.enabled; FileCSI = $aks.storageProfile.fileCsiDriver.enabled; BlobCSI = $aks.storageProfile.blobCsiDriver.enabled
    AddOns = $addons
  } | Format-List | Out-String -Width 300)
  SaveObj '43-aks-nodepools.txt' ((AzJson aks nodepool list -g $AksRg --cluster-name $AksName) | Select-Object name, mode, vmSize, count, minCount, maxCount, enableAutoScaling,
    osType, osSku, orchestratorVersion, nodeImageVersion, maxPods, scaleSetPriority, @{n='Zones';e={$_.availabilityZones -join ','}}, @{n='Subnet';e={ ($_.vnetSubnetId -split '/') | Select-Object -Last 1 }})
  Save '44-aks-upgrades-maintenance.txt' {
    az aks get-upgrades -g $AksRg -n $AksName -o table
    'Maintenance windows:'; az aks maintenanceconfiguration list -g $AksRg --cluster-name $AksName -o json
  }
} else { Warn "Could not read AKS $AksName in $AksRg" }

Step 'Networking, DNS, registries, vaults'
$vnets = AzJson network vnet list
SaveObj '45-azure-vnets.txt' $(foreach ($v in $vnets) { foreach ($s in $v.subnets) {
  [pscustomobject]@{ VNet=$v.name; RG=$v.resourceGroup; AddressSpace=($v.addressSpace.addressPrefixes -join ','); Subnet=$s.name; Prefix=$s.addressPrefix; NSG=(($s.networkSecurityGroup.id -split '/') | Select-Object -Last 1) } } })
SaveObj '46-azure-private-dns.txt' ((AzJson network private-dns zone list) | Select-Object name, resourceGroup, numberOfRecordSets, numberOfVirtualNetworkLinks)
SaveObj '47-azure-acr.txt' ((AzJson acr list) | Select-Object name, resourceGroup, @{n='sku';e={$_.sku.name}}, loginServer, adminUserEnabled, publicNetworkAccess)
SaveObj '48-azure-keyvaults.txt' ((AzJson keyvault list) | Select-Object name, resourceGroup, location)

# =================================================================== KUBERNETES
if (-not $SkipKubernetes) {
  Step 'Kubernetes (read-only kubectl get)'
  if (-not (Has kubectl)) { Warn 'kubectl not found - skipping' }
  else {
    $ctx = kubectl config current-context
    if ($ctx -notmatch $AksName) { Warn "kubectl context is '$ctx' - expected $AksName. Results may be for a different cluster." }
    Save '50-k8s-nodes.txt'      { kubectl get nodes -o wide; ''; kubectl top nodes }
    Save '51-k8s-namespaces.txt' { kubectl get ns; ''; kubectl get resourcequota,limitrange -A }
    Save '52-k8s-workloads.txt'  { kubectl get deploy,sts,ds,cronjob -A -o wide; ''; kubectl get hpa,pdb -A }
    Save '53-k8s-network.txt'    { kubectl get svc -A -o wide; ''; kubectl get ingress -A; ''; kubectl get ingressclass; ''; kubectl get networkpolicy -A }
    Save '54-k8s-storage.txt'    { kubectl get sc; ''; kubectl get pv; ''; kubectl get pvc -A }
    Save '55-k8s-helm.txt'       { if (Has helm) { helm list -A } else { 'helm not installed' } }
    Save '56-k8s-crds.txt'       { kubectl get crd }
    Save '57-k8s-rbac.txt'       { kubectl get clusterrolebinding -o wide }

    # Which apps use persistent storage, and do they run as root? (directly relevant to the .NET 10 / non-root issue)
    $wl = @()
    $wl += (kubectl get deploy -A -o json | ConvertFrom-Json).items
    $wl += (kubectl get sts -A -o json | ConvertFrom-Json).items
    $appRows = foreach ($w in $wl) {
      $ps = $w.spec.template.spec
      $claims = @($ps.volumes | Where-Object persistentVolumeClaim | ForEach-Object { $_.persistentVolumeClaim.claimName })
      $claims += @($w.spec.volumeClaimTemplates | ForEach-Object { "$($_.metadata.name) (template)" })
      [pscustomobject]@{
        Namespace = $w.metadata.namespace; Kind = $w.kind; Name = $w.metadata.name; Replicas = $w.spec.replicas
        Images = ($ps.containers.image -join ' | ')
        PodRunAsUser = $ps.securityContext.runAsUser; PodRunAsNonRoot = $ps.securityContext.runAsNonRoot; FsGroup = $ps.securityContext.fsGroup
        ContainerRunAsUser = (($ps.containers | ForEach-Object { $_.securityContext.runAsUser }) -join ',')
        PVCs = ($claims -join ', ')
        HelmRelease = $w.metadata.annotations.'meta.helm.sh/release-name'
      }
    }
    SaveObj '58-k8s-apps-security-storage.csv' ($appRows | Sort-Object Namespace, Name)

    $pods = (kubectl get pods -A -o json | ConvertFrom-Json).items
    SaveObj '59-k8s-images.txt' ($pods | ForEach-Object { $_.spec.containers.image } | Group-Object | Sort-Object Count -Descending | Select-Object Count, Name)
  }
}

# =================================================================== PACKAGE
Step 'Packaging'
@"
AKS environment map - collected $(Get-Date -f 'yyyy-MM-dd HH:mm') by $env:USERNAME
Read-only. Variable values and secrets were NOT collected (names only).
Pipeline logs are as stored in Azure DevOps (secret values are masked there).
"@ | Set-Content (Join-Path $Out 'README.txt') -Encoding utf8
$zip = "$Out.zip"
Compress-Archive -Path "$Out\*" -DestinationPath $zip -Force
Write-Host "`nDone. Upload this file to Claude:`n  $zip" -ForegroundColor Green

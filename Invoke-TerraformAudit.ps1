<#
.SYNOPSIS
  Read-only audit of the CABI AKS Terraform estate. Makes NO changes.

.DESCRIPTION
  Checks: Azure DevOps service connections (+ secret expiry, rights), leaver access,
  Terraform state storage (protection, state files, stuck locks), pipelines, repos,
  branch policies, variable groups, AKS versions, and optionally a local code scan.

  Prereqs:  az login  (already done)
            az extension add --name azure-devops
            az devops login   (or be signed in to Azure DevOps with the same account)

.EXAMPLE
  .\Invoke-TerraformAudit.ps1
  .\Invoke-TerraformAudit.ps1 -CodePath C:\Repos\Platform
#>
param(
  [string]$Org            = 'https://dev.azure.com/CABIADS',
  [string]$Project        = 'Platform',
  [string]$Subscription   = '5fe68b07-2c76-43d6-82e7-cf27c270d878',   # WIRE Project
  [string]$StateRg        = 'production-static',
  [string]$StateAccount   = 'tfstatestoragecabi',
  [string]$StateContainer = 'tf-state',
  [string]$LeaverName     = 'Ankit',
  [string]$CodePath       = '',          # optional: local folder with cloned repos
  [int]$WarnDays          = 60,
  [string]$ReportPath     = ".\terraform-audit-$(Get-Date -f yyyyMMdd-HHmm).txt"
)

function AzJson {
  # Runs az, returns parsed JSON or $null (never throws)
  $out = & az @args -o json 2>$null
  if ($LASTEXITCODE -eq 0 -and $out) { return (($out -join "`n") | ConvertFrom-Json) }
  return $null
}
function Section($t) { Write-Host "`n==== $t ====" -ForegroundColor Cyan }
function Warn($t)    { Write-Host "  [!] $t" -ForegroundColor Yellow }
function Show($o)    { if ($o) { $o | Format-Table -AutoSize -Wrap | Out-String -Width 220 | Write-Host } else { Write-Host "  (none / no access)" } }

Start-Transcript -Path $ReportPath | Out-Null
az account set --subscription $Subscription
az devops configure --defaults organization=$Org project=$Project | Out-Null

# ---------------------------------------------------------------- 1
Section "1. Service connections (Azure DevOps -> Azure)"
$eps = AzJson devops service-endpoint list --detect false
$epRows = foreach ($e in $eps) {
  [pscustomobject]@{
    Name      = $e.name
    Type      = $e.type
    Auth      = $e.authorization.scheme
    AppId     = $e.authorization.parameters.serviceprincipalid
    CreatedBy = $e.createdBy.displayName
    Ready     = $e.isReady
  }
}
Show $epRows
$epRows | Where-Object { $_.CreatedBy -match $LeaverName } | ForEach-Object { Warn "Service connection '$($_.Name)' was created by $($_.CreatedBy)" }

foreach ($r in ($epRows | Where-Object AppId | Sort-Object AppId -Unique)) {
  Write-Host "`n  -- $($r.Name)  (appId $($r.AppId))"
  if ($r.Auth -eq 'WorkloadIdentityFederation') { Write-Host "  Federated credential: no secret to expire." }
  else {
    $creds = AzJson ad app credential list --id $r.AppId
    if (-not $creds) { Warn "Could not read app credentials (need directory read rights)." }
    foreach ($c in $creds) {
      $days = [int]((Get-Date $c.endDateTime) - (Get-Date)).TotalDays
      Write-Host ("  Secret '{0}' expires {1:yyyy-MM-dd} ({2} days)" -f $c.displayName, (Get-Date $c.endDateTime), $days)
      if ($days -lt $WarnDays) { Warn "Secret expires in $days days - pipelines will fail when it does." }
    }
  }
  $roles = AzJson role assignment list --assignee $r.AppId --scope "/subscriptions/$Subscription" --include-inherited
  Show ($roles | Select-Object roleDefinitionName, scope)
}

# ---------------------------------------------------------------- 2
Section "2. Leaver check: $LeaverName"
$users = AzJson ad user list --display-name $LeaverName
Show ($users | Select-Object displayName, userPrincipalName, accountEnabled)
foreach ($u in $users) {
  $ra = AzJson role assignment list --assignee $u.id --scope "/subscriptions/$Subscription" --include-inherited
  if ($ra) { Warn "$($u.userPrincipalName) still has Azure role assignments:"; Show ($ra | Select-Object roleDefinitionName, scope) }
}
Write-Host "  Note: other users' PATs can only be reviewed by an ADO org admin (Organization settings -> Personal access tokens)."

# ---------------------------------------------------------------- 3
Section "3. Terraform state storage ($StateAccount)"
$sa = AzJson storage account show -n $StateAccount -g $StateRg
if ($sa) {
  Show ([pscustomobject]@{
    PublicNetwork   = $sa.publicNetworkAccess
    BlobPublic      = $sa.allowBlobPublicAccess
    SharedKeyAccess = $sa.allowSharedKeyAccess
    MinTls          = $sa.minimumTlsVersion
  })
  $bp = AzJson storage account blob-service-properties show -n $StateAccount -g $StateRg
  $prot = [pscustomobject]@{
    Versioning         = $bp.isVersioningEnabled
    BlobSoftDelete     = "$($bp.deleteRetentionPolicy.enabled) ($($bp.deleteRetentionPolicy.days) days)"
    ContainerSoftDelete= "$($bp.containerDeleteRetentionPolicy.enabled) ($($bp.containerDeleteRetentionPolicy.days) days)"
  }
  Show $prot
  if (-not $bp.isVersioningEnabled)            { Warn "Blob versioning is OFF - no easy rollback of a corrupted state file." }
  if (-not $bp.deleteRetentionPolicy.enabled)  { Warn "Blob soft delete is OFF." }

  $locks = AzJson lock list -g $StateRg
  if (-not $locks) { Warn "No resource locks on $StateRg - the state account can be deleted." } else { Show ($locks | Select-Object name, level) }

  Write-Host "`n  Who has access to the state account:"
  Show ((AzJson role assignment list --scope $sa.id --include-inherited) | Select-Object principalName, roleDefinitionName)

  Write-Host "  State files (each = one Terraform stack):"
  $blobs = AzJson storage blob list --account-name $StateAccount -c $StateContainer --auth-mode login
  if (-not $blobs) { Warn "Could not list blobs - you need 'Storage Blob Data Reader' on the account." }
  Show ($blobs | Select-Object name,
        @{n='LastModified';e={$_.properties.lastModified}},
        @{n='KB';e={[math]::Round($_.properties.contentLength/1KB,1)}},
        @{n='Lease';e={$_.properties.lease.state}})
  $blobs | Where-Object { $_.properties.lease.state -eq 'leased' } | ForEach-Object { Warn "State '$($_.name)' is LEASED (locked) - a run may be in progress or a lock is stuck." }
}

# ---------------------------------------------------------------- 4
Section "4. Pipelines, repos and branch protection"
$pipes = AzJson pipelines list --detect false
Show ($pipes | Select-Object name, path, @{n='Repo';e={$_.repository.name}}, @{n='Yaml';e={$_.process.yamlFilename}})

Write-Host "  Last 15 runs (which branches actually run the pipelines):"
$runs = AzJson pipelines runs list --top 15 --detect false
Show ($runs | Select-Object @{n='Pipeline';e={$_.definition.name}}, sourceBranch, result, finishTime, @{n='By';e={$_.requestedFor.displayName}})

$repos = AzJson repos list --detect false
foreach ($rp in $repos) {
  $br = ($rp.defaultBranch -replace '^refs/heads/','')
  $pol = AzJson repos policy list --repository-id $rp.id --branch "refs/heads/$br" --detect false
  $p = $pol | Where-Object isEnabled
  Write-Host ("  {0} ({1}): {2} policies" -f $rp.name, $br, @($p).Count)
  if (-not $p) { Warn "No branch policies on $($rp.name)/$br - anyone with write access can push straight to it." }
  else { Show ($p | Select-Object @{n='Policy';e={$_.type.displayName}}, isBlocking) }
}

Write-Host "  Variable groups (names only, no values):"
$vgs = AzJson pipelines variable-group list --detect false
Show ($vgs | Select-Object name, type,
      @{n='Variables';e={($_.variables.PSObject.Properties.Name) -join ', '}})

Write-Host "  Environments (approval gates live here):"
Show ((AzJson devops invoke --area distributedtask --resource environments --route-parameters project=$Project --api-version 7.1 --detect false).value | Select-Object name, id)

# ---------------------------------------------------------------- 5
Section "5. AKS clusters in subscription"
$aks = AzJson aks list
$aksRows = foreach ($k in $aks) {
  $up = AzJson aks get-upgrades -g $k.resourceGroup -n $k.name
  [pscustomobject]@{
    Name      = $k.name
    RG        = $k.resourceGroup
    Version   = $k.kubernetesVersion
    Tier      = $k.sku.tier
    State     = $k.provisioningState
    Upgrades  = ($up.controlPlaneProfile.upgrades.kubernetesVersion -join ', ')
  }
}
Show $aksRows

# ---------------------------------------------------------------- 6
if ($CodePath -and (Test-Path $CodePath)) {
  Section "6. Code scan: $CodePath"
  $tf = Get-ChildItem $CodePath -Recurse -Include *.tf,*.tfvars -File -ErrorAction SilentlyContinue |
        Where-Object FullName -notmatch '\\\.terraform\\'
  Write-Host "  .tf/.tfvars files: $(@($tf).Count)"

  Write-Host "  Terraform / provider version pins:"
  Show ($tf | Select-String -Pattern 'required_version|source\s*=\s*"hashicorp|version\s*=\s*"[~>=<]' |
        Select-Object @{n='File';e={$_.Path.Replace($CodePath,'')}}, LineNumber, @{n='Line';e={$_.Line.Trim()}})

  Write-Host "  Backends:"
  Show ($tf | Select-String -Pattern 'backend\s+"' | Select-Object @{n='File';e={$_.Path.Replace($CodePath,'')}}, LineNumber)

  Write-Host "  Resource types managed:"
  Show ($tf | Select-String -Pattern '^\s*resource\s+"([^"]+)"' |
        ForEach-Object { $_.Matches[0].Groups[1].Value } | Group-Object | Sort-Object Count -Descending | Select-Object Count, Name)

  $lock = Get-ChildItem $CodePath -Recurse -Filter .terraform.lock.hcl -File -ErrorAction SilentlyContinue
  if (-not $lock) { Warn "No .terraform.lock.hcl committed - provider versions can change between runs." }

  $dep = $tf | Select-String -Pattern 'resource\s+"kubernetes_(storage_class|namespace|secret|config_map|deployment|service)"\s'
  if ($dep) { Warn "Deprecated kubernetes_* resources (should move to *_v1):"; Show ($dep | Select-Object @{n='File';e={$_.Path.Replace($CodePath,'')}}, LineNumber) }

  $sec = $tf | Select-String -Pattern '(password|secret|client_secret|access_key|sas_token)\s*=\s*"[^"$]{6,}"'
  if ($sec) { Warn "Possible hard-coded secrets (check these):"; Show ($sec | Select-Object @{n='File';e={$_.Path.Replace($CodePath,'')}}, LineNumber) }

  $ign = $tf | Select-String -Pattern 'ignore_changes'
  if ($ign) { Write-Host "  ignore_changes used (hidden drift):"; Show ($ign | Select-Object @{n='File';e={$_.Path.Replace($CodePath,'')}}, LineNumber) }
}

Stop-Transcript | Out-Null
Write-Host "`nReport saved to $ReportPath" -ForegroundColor Green

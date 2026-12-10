<#
.SYNOPSIS
  Gives a user access to specific Azure DevOps repos through a project group, then checks it worked.
  Default: Tomas Baltusis (AppDS) -> Read on the two Helm/deployment repos in CABIADS/CabiSites.

.DESCRIPTION
  1. Finds (or creates) the project group "Helm chart readers (NGINX migration)" in CabiSites.
  2. Lets the group see the project ("View project-level information").
  3. Adds the user to the group.
  4. Gives the group Read on each repo (plus Contribute / Create branch / Contribute to PRs with -Contribute).
  5. Shows the user's effective permissions, so you can see it's right.
  Safe to run again: it only adds what's missing. Nothing else in the project is changed.

.EXAMPLE
  .\Grant-AdoRepoAccess.ps1 -CheckOnly      # just shows current state, changes nothing
  .\Grant-AdoRepoAccess.ps1                 # read only access
  .\Grant-AdoRepoAccess.ps1 -Contribute     # also lets him push branches and raise pull requests

.NOTES
  Needs Azure CLI (winget install Microsoft.AzureCLI). The script adds the azure-devops extension and signs you in.
  Run as yourself (an ADO project/collection admin).
#>
[CmdletBinding()]
param(
    [string]   $Org     = 'https://dev.azure.com/CABIADS',
    [string]   $Project = 'CabiSites',
    [string]   $User    = 'tomas.baltusis@appds.eu',
    [string]   $Group   = 'Helm chart readers (NGINX migration)',
    [string[]] $Repos   = @('Cabi.Microservice.HelmChart.2021', 'Cabi.Kubernetes.Deployment.2021'),
    [switch]   $Contribute,
    [switch]   $CheckOnly
)
$ErrorActionPreference = 'Stop'

function Az {   # run az, stop on failure, return parsed JSON
    $out = & az @args --only-show-errors -o json
    if ($LASTEXITCODE -ne 0) { throw "az $($args -join ' ') failed" }
    if ($out) { ($out -join "`n") | ConvertFrom-Json }
}

# --- sign in ---------------------------------------------------------------------------------------
if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw 'Azure CLI not found. Install it with: winget install Microsoft.AzureCLI  (then open a new PowerShell window)' }
& az extension show --name azure-devops --only-show-errors *> $null
if ($LASTEXITCODE -ne 0) { Write-Host 'Adding the azure-devops CLI extension...'; & az extension add --name azure-devops --only-show-errors }
& az account show --only-show-errors *> $null
if ($LASTEXITCODE -ne 0) { Write-Host 'Sign in with your CABI account in the browser window...'; & az login --allow-no-subscriptions --only-show-errors | Out-Null }
& az devops configure --defaults organization=$Org project=$Project

$GitNs     = '2e9eb7ed-3c0a-47d4-87c1-0ffdd275fd87'   # Git Repositories security namespace
$ProjectNs = '52d39943-cb85-4d7f-8fa8-c6baac873819'   # Project security namespace
$bits = 2                                             # Read
if ($Contribute) { $bits = $bits + 4 + 16 + 16384 }   # + Contribute, Create branch, Contribute to pull requests

# --- look things up --------------------------------------------------------------------------------
$projectId = (Az devops project show --project $Project).id
$userObj   = Az devops user show --user $User
if (-not $userObj) { throw "$User isn't a user in $Org. Add him in Organization settings > Users first (Basic)." }
$userDesc  = $userObj.user.descriptor
Write-Host "User:    $($userObj.user.displayName) <$User>, access level $($userObj.accessLevel.licenseDisplayName)"

$grp = (Az devops security group list --project $Project --scope project).graphGroups |
       Where-Object { $_.displayName -eq $Group } | Select-Object -First 1
if (-not $grp) {
    if ($CheckOnly) { Write-Host "Group '$Group' doesn't exist yet." -ForegroundColor Yellow; return }
    Write-Host "Creating group '$Group'..."
    $grp = Az devops security group create --name $Group --project $Project --description 'Repo access for the AppDS NGINX to F5 NGINX migration. Remove members when the migration ends.'
}
$grpDesc = $grp.descriptor
Write-Host "Group:   $($grp.principalName)"

# --- make the changes ------------------------------------------------------------------------------
if (-not $CheckOnly) {
    # 1. group can see the project
    $null = Az devops security permission update --namespace-id $ProjectNs --subject $grpDesc `
              --token ('$PROJECT:vstfs:///Classification/TeamProject/' + $projectId) --allow-bit 1 --merge true
    # 2. user in the group
    $members = Az devops security group membership list --id $grpDesc
    $isMember = $members -and ($members.PSObject.Properties | Where-Object { $_.Value.principalName -eq $User -or $_.Name -eq $userDesc })
    if ($isMember) { Write-Host "$User is already in the group." }
    else { $null = Az devops security group membership add --group-id $grpDesc --member-id $userDesc; Write-Host "Added $User to the group." -ForegroundColor Green }
    # 3. group gets Read (and Contribute if asked) on each repo
    foreach ($r in $Repos) {
        $repoId = (Az repos show --repository $r).id
        $null = Az devops security permission update --namespace-id $GitNs --subject $grpDesc `
                  --token "repoV2/$projectId/$repoId" --allow-bit $bits --merge true
        Write-Host "Set permissions on $r." -ForegroundColor Green
    }
}

# --- check: what the user actually gets ------------------------------------------------------------
Write-Host "`nGroup members:"
$members = Az devops security group membership list --id $grpDesc
if ($members) { $members.PSObject.Properties | ForEach-Object { Write-Host "  - $($_.Value.displayName) <$($_.Value.principalName)>" } } else { Write-Host '  (none)' }

$want = 'GenericRead', 'GenericContribute', 'CreateBranch', 'PullRequestContribute', 'ForcePush', 'ManagePermissions'
$tokens = @(@{ Name = "Project $Project"; Ns = $ProjectNs; Token = ('$PROJECT:vstfs:///Classification/TeamProject/' + $projectId); Want = @('GENERIC_READ') })
foreach ($r in $Repos) { $tokens += @{ Name = $r; Ns = $GitNs; Token = "repoV2/$projectId/$((Az repos show --repository $r).id)"; Want = $want } }

foreach ($t in $tokens) {
    Write-Host "`n$($t.Name) - effective permissions for $User"
    $res = Az devops security permission show --namespace-id $t.Ns --subject $userDesc --token $t.Token
    $perms = @($res)[0].acesDictionary.PSObject.Properties.Value.resolvedPermissions
    $perms | Where-Object { $_.name -in $t.Want } | ForEach-Object {
        $c = if ($_.effectivePermission -like 'Allow*') { 'Green' } else { 'Gray' }
        Write-Host ("  {0,-45} {1}" -f $_.displayName, $_.effectivePermission) -ForegroundColor $c
    }
}
Write-Host "`nIf Read and View project-level information show Allow, ask him to sign out of ADO (or use a private window) and open the repo link again."
Write-Host "Anyone else in the group who shouldn't be (e.g. Phil) can be removed with:"
Write-Host "  az devops security group membership remove --group-id $grpDesc --member-id <their email> --yes"

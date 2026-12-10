<#
.SYNOPSIS
  One-off: gives the Azure Automation account's managed identity the Microsoft Graph permissions the
  work plan sync needs, and write access to the Systems Engineering SharePoint site only.

.DESCRIPTION
  Run by a Microsoft 365 / Entra ID admin (Privileged Role Administrator or Global Administrator,
  plus SharePoint Administrator for the site grant). Safe to run again: it skips what is already there.

  Application permissions granted to the managed identity (Microsoft Graph):
    Tasks.ReadWrite.All  read and update the IT Infrastructure Teams Group plan in Planner
    Group.Read.All       read the plan's group, buckets and labels
    User.Read.All        turn Planner assignees into names and emails
    Sites.Selected       no SharePoint access by itself; this script then grants 'write' on ONE site:
                         https://cabi852.sharepoint.com/sites/SystemsEngineering
                         (the dashboard lists and the Team Planning folder)

.EXAMPLE
  .\Grant-WorkPlanAutomation.ps1 -ManagedIdentityObjectId 00000000-0000-0000-0000-000000000000
#>
param(
    [Parameter(Mandatory)] [string] $ManagedIdentityObjectId,   # Automation account > Identity > Object (principal) ID
    [string] $SiteUrl = 'https://cabi852.sharepoint.com/sites/SystemsEngineering',
    [ValidateSet('write', 'owner')] [string] $SiteRole = 'write'
)
$ErrorActionPreference = 'Stop'
Import-Module Microsoft.Graph.Authentication
Connect-MgGraph -Scopes 'AppRoleAssignment.ReadWrite.All', 'Application.Read.All', 'Sites.FullControl.All' -NoWelcome

$graph = (Invoke-MgGraphRequest -Uri "v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'" -OutputType Hashtable).value[0]
$mi = Invoke-MgGraphRequest -Uri "v1.0/servicePrincipals/$ManagedIdentityObjectId" -OutputType Hashtable
Write-Host "Managed identity: $($mi.displayName) (app ID $($mi.appId))"
$have = @((Invoke-MgGraphRequest -Uri "v1.0/servicePrincipals/$ManagedIdentityObjectId/appRoleAssignments" -OutputType Hashtable).value | ForEach-Object { $_.appRoleId })

foreach ($perm in 'Tasks.ReadWrite.All', 'Group.Read.All', 'User.Read.All', 'Sites.Selected') {
    $role = $graph.appRoles | Where-Object { $_.value -eq $perm -and $_.allowedMemberTypes -contains 'Application' }
    if ($role.id -in $have) { Write-Host "Already granted: $perm"; continue }
    $null = Invoke-MgGraphRequest -Method POST -Uri "v1.0/servicePrincipals/$ManagedIdentityObjectId/appRoleAssignments" -Body @{
        principalId = $ManagedIdentityObjectId; resourceId = $graph.id; appRoleId = $role.id }
    Write-Host "Granted: $perm"
}

$u = [uri]$SiteUrl
$site = Invoke-MgGraphRequest -Uri "v1.0/sites/$($u.Host):$($u.AbsolutePath.TrimEnd('/'))" -OutputType Hashtable
$existing = @((Invoke-MgGraphRequest -Uri "v1.0/sites/$($site.id)/permissions" -OutputType Hashtable).value |
    Where-Object { @($_.grantedToIdentitiesV2 + $_.grantedToIdentities | ForEach-Object { $_.application.id }) -contains $mi.appId })
if ($existing) { Write-Host "Site access already granted on $($site.displayName): $($existing[0].roles -join ', ')" }
else {
    $null = Invoke-MgGraphRequest -Method POST -Uri "v1.0/sites/$($site.id)/permissions" -Body @{
        roles = @($SiteRole); grantedToIdentities = @(@{ application = @{ id = $mi.appId; displayName = $mi.displayName } }) }
    Write-Host "Granted '$SiteRole' on $($site.displayName) only."
}
Write-Host 'Done. Permissions can take a few minutes to apply.'
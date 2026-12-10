<#
.SYNOPSIS
    One-off: gives the work plan Grafana loader's app registration READ access to the Systems Engineering
    SharePoint site only (Microsoft Graph Sites.Selected), and checks it works.

.DESCRIPTION
    Sites.Selected means the app can see nothing in SharePoint until a site is granted to it explicitly.
    This script grants exactly one site, read-only. Run it once after creating the app registration
    (README.md, step 1) and granting admin consent for Sites.Selected.

    Needs: Microsoft.Graph.Authentication, and an account that can consent to Sites.FullControl.All
    (a Global Admin or SharePoint Admin) - used only for this grant.

.EXAMPLE
    .\Grant-WorkPlanSiteAccess.ps1 -ClientId 00000000-0000-0000-0000-000000000000 -WhatIf
.EXAMPLE
    .\Grant-WorkPlanSiteAccess.ps1 -ClientId 00000000-0000-0000-0000-000000000000
.EXAMPLE
    .\Grant-WorkPlanSiteAccess.ps1 -ClientId <id> -List      # show what is granted on the site now
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)] [string] $ClientId,
    [string] $DisplayName = 'CABI Grafana work plan loader',
    [string] $SiteUrl = 'https://cabi852.sharepoint.com/sites/SystemsEngineering',
    [switch] $List
)
$ErrorActionPreference = 'Stop'
Import-Module Microsoft.Graph.Authentication
Connect-MgGraph -Scopes 'Sites.FullControl.All' -NoWelcome

$u = [uri]$SiteUrl
$site = Invoke-MgGraphRequest -Uri "v1.0/sites/$($u.Host):$($u.AbsolutePath.TrimEnd('/'))" -OutputType Hashtable
Write-Host "Site: $($site.displayName) ($($site.id))" -ForegroundColor Cyan

$perms = @((Invoke-MgGraphRequest -Uri "v1.0/sites/$($site.id)/permissions" -OutputType Hashtable).value)
$mine = $perms | Where-Object { $_.grantedToIdentitiesV2.application.id -contains $ClientId -or $_.grantedToIdentities.application.id -contains $ClientId }
if ($List) {
    $perms | ForEach-Object { [pscustomobject]@{ Roles = $_.roles -join ','; App = (@($_.grantedToIdentitiesV2.application.displayName) + @($_.grantedToIdentities.application.displayName) | Select-Object -First 1); AppId = (@($_.grantedToIdentitiesV2.application.id) + @($_.grantedToIdentities.application.id) | Select-Object -First 1) } } | Format-Table -AutoSize
    return
}
if ($mine) {
    Write-Host "Already granted: $($mine.roles -join ', ')" -ForegroundColor Green
} elseif ($PSCmdlet.ShouldProcess($site.displayName, "Grant READ to app $ClientId ($DisplayName)")) {
    $body = @{ roles = @('read'); grantedToIdentities = @(@{ application = @{ id = $ClientId; displayName = $DisplayName } }) } | ConvertTo-Json -Depth 5
    $r = Invoke-MgGraphRequest -Method POST -Uri "v1.0/sites/$($site.id)/permissions" -Body $body -ContentType 'application/json' -OutputType Hashtable
    Write-Host "Granted: $($r.roles -join ', ') on $($site.displayName)" -ForegroundColor Green
}
Write-Host "Next: test from kubernetes-master-01 with ./install-workplan.sh --load (or the loader's --dry-run)." -ForegroundColor Cyan

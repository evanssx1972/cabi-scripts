<#
.SYNOPSIS
    Read-only audit of an Azure DevOps organisation for traces of a user who has left.

.DESCRIPTION
    Checks (nothing is changed or removed):
      1. User entitlement  - still a member? licence? last access date
      2. Organisation owner - is the leaver the owner?
      3. Group memberships  - e.g. Project Collection Administrators, Project Administrators
      4. Service connections created by the leaver (per project)
      5. Build/YAML pipelines authored by the leaver (flags ones with schedules)
      6. Classic release pipelines created/modified by the leaver
      7. Agent pools created/owned by the leaver
      8. Service hook subscriptions created/modified by the leaver
      9. Personal Access Tokens still active (needs Entra sign-in via az CLI; not available with a PAT)
     10. Entra ID account state + app registrations owned (optional, -CheckEntra, needs Microsoft.Graph module)

    Results are shown on screen and exported to CSV.

.PARAMETER Organization
    Azure DevOps organisation name. Defaults to CABIADS (https://dev.azure.com/CABIADS)

.PARAMETER User
    The leaver's email / UPN (best) or display name. Defaults to A.Kaushik@cabi.org

.PARAMETER Pat
    Optional Personal Access Token (read scopes). If omitted, the script uses an Entra token
    from Azure CLI ("az login" first) - recommended, and needed for the PAT check.

.PARAMETER CheckEntra
    Also check the Entra ID account and app registrations it owns (needs Microsoft.Graph module).

.EXAMPLE
    # Defaults to CABIADS / A.Kaushik@cabi.org
    az login
    .\Check-AzDoLeaver.ps1 -CheckEntra

.EXAMPLE
    .\Check-AzDoLeaver.ps1 -Pat (Read-Host "PAT")

.EXAMPLE
    # Re-use for a different leaver
    .\Check-AzDoLeaver.ps1 -User someone.else@cabi.org
#>
[CmdletBinding()]
param(
    [string]$Organization = 'CABIADS',
    [string]$User = 'A.Kaushik@cabi.org',
    [string]$Pat,
    [switch]$CheckEntra,
    [string]$CsvPath = ".\AzDo-Leaver-Audit-$(Get-Date -Format 'yyyyMMdd-HHmm').csv"
)

$ErrorActionPreference = 'Stop'
$api = 'api-version=7.1'
$apiPreview = 'api-version=7.1-preview.1'
$usingPat = [bool]$Pat

# ---------- Authentication ----------
if ($usingPat) {
    $b64 = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(":$Pat"))
    $headers = @{ Authorization = "Basic $b64" }
}
else {
    if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
        throw "Azure CLI not found. Install it and run 'az login', or pass -Pat."
    }
    # 499b84ac-... is the Azure DevOps resource ID
    $token = az account get-access-token --resource 499b84ac-1321-427f-aa17-267ca6975798 --query accessToken -o tsv
    if (-not $token) { throw "Could not get a token from Azure CLI. Run 'az login' first." }
    $headers = @{ Authorization = "Bearer $token" }
}

# ---------- Helpers ----------
$findings = New-Object System.Collections.Generic.List[object]
function Add-Finding($Area, $Item, $Detail, $Action) {
    $findings.Add([pscustomobject]@{ Area = $Area; Item = $Item; Detail = $Detail; SuggestedAction = $Action })
}

function Invoke-AzDo {
    # GET with support for x-ms-continuationtoken paging. Returns all 'value' items (or the raw object).
    param([string]$Url)
    $all = @()
    $token = $null
    do {
        $u = $Url
        if ($token) { $u += ($(if ($u -like '*`?*') { '&' } else { '?' }) + "continuationToken=$([uri]::EscapeDataString($token))") }
        $resp = Invoke-WebRequest -Uri $u -Headers $headers -Method Get -UseBasicParsing
        $body = $resp.Content | ConvertFrom-Json
        $token = $null
        if ($resp.Headers['x-ms-continuationtoken']) { $token = [string]$resp.Headers['x-ms-continuationtoken'] }
        if ($body.PSObject.Properties.Name -contains 'value') { $all += @($body.value) } else { return $body }
    } while ($token)
    return $all
}

function Test-IsLeaver($identity) {
    # Matches an identity-ref object (displayName / uniqueName / mailAddress / principalName / id)
    if ($null -eq $identity) { return $false }
    $fields = @($identity.displayName, $identity.uniqueName, $identity.mailAddress, $identity.principalName, $identity.id)
    foreach ($f in $fields) {
        if ($f -and ($f -eq $User -or $f -like "*$User*")) { return $true }
        if ($f -and $script:LeaverIds -contains $f) { return $true }
    }
    return $false
}

function Write-Step($text) { Write-Host "`n>> $text" -ForegroundColor Cyan }

$script:LeaverIds = @()
$org = $Organization

# ---------- 1. User entitlement ----------
Write-Step "Checking organisation membership / licence"
try {
    $filter = [uri]::EscapeDataString("name eq '$User'")
    $ent = Invoke-RestMethod -Headers $headers -Uri "https://vsaex.dev.azure.com/$org/_apis/userentitlements?`$filter=$filter&$api"
    $members = @($ent.members) + @($ent.items) | Where-Object { $_ }
    if ($members.Count -eq 0) {
        Write-Host "   Not found as a member - good." -ForegroundColor Green
        Add-Finding 'Membership' $User 'Not a member of the organisation' 'None'
    }
    foreach ($m in $members) {
        $script:LeaverIds += $m.id
        $la = $m.lastAccessedDate
        Write-Host "   STILL A MEMBER: $($m.user.displayName) <$($m.user.principalName)>  Licence: $($m.accessLevel.licenseDisplayName)  Last access: $la" -ForegroundColor Yellow
        Add-Finding 'Membership' "$($m.user.displayName) <$($m.user.principalName)>" "Licence: $($m.accessLevel.licenseDisplayName); Status: $($m.accessLevel.status); Last access: $la" 'Remove from organisation (Organization settings > Users) after reassigning anything below'
    }
}
catch { Write-Warning "   Entitlement check failed: $($_.Exception.Message)" }

# ---------- Find the user in Graph (for group memberships / PATs) ----------
Write-Step "Looking up user in Azure DevOps Graph"
$graphUser = $null
try {
    $graphUsers = Invoke-AzDo "https://vssps.dev.azure.com/$org/_apis/graph/users?subjectTypes=aad,msa&$apiPreview"
    $graphUser = $graphUsers | Where-Object { Test-IsLeaver $_ } | Select-Object -First 1
    if ($graphUser) {
        $script:LeaverIds += $graphUser.originId
        Write-Host "   Found: $($graphUser.displayName) <$($graphUser.principalName)>"
    }
    else { Write-Host "   Not found in Graph." -ForegroundColor Green }
}
catch { Write-Warning "   Graph lookup failed: $($_.Exception.Message)" }

# ---------- 2. Organisation owner ----------
Write-Step "Checking organisation owner"
try {
    # Owner is exposed on the Organization settings page data; this endpoint returns it for org admins.
    $orgInfo = Invoke-RestMethod -Headers $headers -Uri "https://vssps.dev.azure.com/$org/_apis/Organization/Collections/$org`?$apiPreview" -ErrorAction Stop
    $ownerId = $orgInfo.owner
    if ($ownerId -and $script:LeaverIds -contains $ownerId) {
        Write-Host "   LEAVER IS THE ORGANISATION OWNER" -ForegroundColor Red
        Add-Finding 'Org owner' $org 'Leaver is the organisation owner' 'Change owner first: Organization settings > Overview > Change owner'
    }
    elseif ($ownerId) { Write-Host "   Owner is someone else - good." -ForegroundColor Green }
    else { throw "owner not returned" }
}
catch {
    Write-Warning "   Couldn't read the owner automatically - check manually: https://dev.azure.com/$org/_settings/organizationOverview"
    Add-Finding 'Org owner' $org 'Not checked automatically' "Check Owner on https://dev.azure.com/$org/_settings/organizationOverview"
}

# ---------- 3. Group memberships ----------
if ($graphUser) {
    Write-Step "Checking group memberships"
    try {
        $mships = Invoke-AzDo "https://vssps.dev.azure.com/$org/_apis/graph/Memberships/$($graphUser.descriptor)?direction=up&$apiPreview"
        foreach ($ms in $mships) {
            $g = Invoke-RestMethod -Headers $headers -Uri "https://vssps.dev.azure.com/$org/_apis/graph/groups/$($ms.containerDescriptor)?$apiPreview"
            $isAdmin = $g.principalName -match 'Administrators'
            $colour = if ($isAdmin) { 'Red' } else { 'Yellow' }
            Write-Host "   Member of: $($g.principalName)" -ForegroundColor $colour
            Add-Finding 'Group membership' $g.principalName $(if ($isAdmin) { 'ADMIN group' } else { '' }) 'Removed automatically when user is removed from org'
        }
        if (-not $mships) { Write-Host "   No direct group memberships." -ForegroundColor Green }
    }
    catch { Write-Warning "   Membership check failed: $($_.Exception.Message)" }
}

# ---------- Projects ----------
$projects = @()
try { $projects = Invoke-AzDo "https://dev.azure.com/$org/_apis/projects?`$top=500&$api" }
catch { Write-Warning "Could not list projects: $($_.Exception.Message)" }
Write-Host "`nScanning $($projects.Count) project(s)..."

foreach ($p in $projects) {
    $pn = $p.name
    $pe = [uri]::EscapeDataString($pn)

    # ---------- 4. Service connections ----------
    try {
        $eps = Invoke-AzDo "https://dev.azure.com/$org/$pe/_apis/serviceendpoint/endpoints?$api"
        foreach ($e in $eps) {
            if (Test-IsLeaver $e.createdBy) {
                Write-Host "   [$pn] Service connection created by leaver: $($e.name) ($($e.type))" -ForegroundColor Yellow
                $spn = if ($e.authorization.parameters.serviceprincipalid) { "SPN: $($e.authorization.parameters.serviceprincipalid)" } else { '' }
                Add-Finding 'Service connection' "[$pn] $($e.name)" "Type: $($e.type); Scheme: $($e.authorization.scheme); $spn" 'Confirm it still works without the leaver; check the SPN/secret owner in Entra'
            }
        }
    }
    catch { Write-Warning "   [$pn] Service connections: $($_.Exception.Message)" }

    # ---------- 5. Build / YAML pipelines ----------
    try {
        $defs = Invoke-AzDo "https://dev.azure.com/$org/$pe/_apis/build/definitions?includeAllProperties=true&$api"
        foreach ($d in $defs) {
            if (Test-IsLeaver $d.authoredBy) {
                $sched = if ($d.triggers | Where-Object { $_.triggerType -eq 'schedule' }) { 'HAS SCHEDULE' } else { '' }
                Write-Host "   [$pn] Pipeline authored by leaver: $($d.name) $sched" -ForegroundColor Yellow
                Add-Finding 'Pipeline' "[$pn] $($d.name)" "Path: $($d.path); $sched (YAML schedules live in the YAML file)" 'Review; reassign ownership if needed'
            }
        }
    }
    catch { Write-Warning "   [$pn] Pipelines: $($_.Exception.Message)" }

    # ---------- 6. Classic release pipelines ----------
    try {
        $rds = Invoke-AzDo "https://vsrm.dev.azure.com/$org/$pe/_apis/release/definitions?$api"
        foreach ($r in $rds) {
            if ((Test-IsLeaver $r.createdBy) -or (Test-IsLeaver $r.modifiedBy)) {
                Write-Host "   [$pn] Release pipeline created/modified by leaver: $($r.name)" -ForegroundColor Yellow
                Add-Finding 'Release pipeline' "[$pn] $($r.name)" "Created by: $($r.createdBy.displayName); Modified by: $($r.modifiedBy.displayName)" 'Review approvers and owners'
            }
        }
    }
    catch { Write-Verbose "   [$pn] Release definitions not available: $($_.Exception.Message)" }
}

# ---------- 7. Agent pools ----------
Write-Step "Checking agent pools"
try {
    $pools = Invoke-AzDo "https://dev.azure.com/$org/_apis/distributedtask/pools?$api"
    foreach ($pool in $pools) {
        if ((Test-IsLeaver $pool.createdBy) -or (Test-IsLeaver $pool.owner)) {
            Write-Host "   Agent pool linked to leaver: $($pool.name) (hosted: $($pool.isHosted))" -ForegroundColor Yellow
            Add-Finding 'Agent pool' $pool.name "Created by: $($pool.createdBy.displayName); Owner: $($pool.owner.displayName)" 'Reassign owner; check what account self-hosted agents run as on the servers'
        }
    }
}
catch { Write-Warning "   Agent pools: $($_.Exception.Message)" }

# ---------- 8. Service hooks ----------
Write-Step "Checking service hooks"
try {
    $subs = Invoke-AzDo "https://dev.azure.com/$org/_apis/hooks/subscriptions?$api"
    foreach ($s in $subs) {
        if ((Test-IsLeaver $s.createdBy) -or (Test-IsLeaver $s.modifiedBy)) {
            Write-Host "   Service hook by leaver: $($s.eventType) -> $($s.consumerId)" -ForegroundColor Yellow
            Add-Finding 'Service hook' "$($s.eventType) -> $($s.consumerId)" "Status: $($s.status)" 'Review target URL; recreate under a service account if still needed'
        }
    }
}
catch { Write-Warning "   Service hooks: $($_.Exception.Message)" }

# ---------- 9. Personal Access Tokens ----------
Write-Step "Checking Personal Access Tokens"
if ($usingPat) {
    Write-Warning "   Skipped - the PAT admin API needs an Entra sign-in. Re-run without -Pat after 'az login'."
    Add-Finding 'PATs' $User 'Not checked (script ran with a PAT)' 'Re-run with az login, or check Organization settings > Policies'
}
elseif ($graphUser) {
    try {
        $pats = Invoke-AzDo "https://vssps.dev.azure.com/$org/_apis/tokenadmin/personalaccesstokens/$($graphUser.descriptor)?$apiPreview"
        $active = @($pats | Where-Object { -not $_.isRevoked -and ([datetime]$_.validTo) -gt (Get-Date) })
        if ($active.Count) {
            foreach ($t in $active) {
                Write-Host "   ACTIVE PAT: $($t.displayName) scopes=$($t.scope) expires=$($t.validTo)" -ForegroundColor Red
                Add-Finding 'PAT' $t.displayName "Scopes: $($t.scope); Expires: $($t.validTo)" 'Revoke (Token Admin API) or disable the Entra account'
            }
        }
        else { Write-Host "   No active PATs." -ForegroundColor Green }
    }
    catch { Write-Warning "   PAT check failed (needs Project Collection Administrator): $($_.Exception.Message)" }
}

# ---------- 10. Entra ID (optional) ----------
if ($CheckEntra) {
    Write-Step "Checking Entra ID"
    try {
        Import-Module Microsoft.Graph.Users -ErrorAction Stop
        if (-not (Get-MgContext)) { Connect-MgGraph -Scopes 'User.Read.All', 'Application.Read.All' -NoWelcome }
        $mg = Get-MgUser -UserId $User -Property 'displayName,userPrincipalName,accountEnabled,id' -ErrorAction Stop
        $state = if ($mg.AccountEnabled) { 'ENABLED' } else { 'disabled' }
        Write-Host "   Entra account $($mg.UserPrincipalName): $state" -ForegroundColor $(if ($mg.AccountEnabled) { 'Red' } else { 'Green' })
        Add-Finding 'Entra account' $mg.UserPrincipalName "Account $state" $(if ($mg.AccountEnabled) { 'Disable the account' } else { 'None' })

        $owned = Get-MgUserOwnedObject -UserId $mg.Id -All
        foreach ($o in $owned) {
            $type = $o.AdditionalProperties['@odata.type']
            if ($type -in '#microsoft.graph.application', '#microsoft.graph.servicePrincipal') {
                $name = $o.AdditionalProperties['displayName']
                Write-Host "   Owns $($type.Split('.')[-1]): $name" -ForegroundColor Yellow
                Add-Finding 'Entra owned object' $name $type 'Add another owner (e.g. you) before the account is deleted'
            }
        }
    }
    catch {
        if ($_.Exception.Message -match 'not found|ResourceNotFound|does not exist') {
            Write-Host "   Entra account not found (deleted)." -ForegroundColor Green
            Add-Finding 'Entra account' $User 'Not found - deleted' 'None'
        }
        else { Write-Warning "   Entra check failed: $($_.Exception.Message)" }
    }
}

# ---------- Summary ----------
Write-Step "Summary"
$findings | Format-Table -AutoSize -Wrap
$findings | Export-Csv -Path $CsvPath -NoTypeInformation
Write-Host "Saved to $CsvPath" -ForegroundColor Cyan
Write-Host "This script is read-only - nothing was changed." -ForegroundColor DarkGray
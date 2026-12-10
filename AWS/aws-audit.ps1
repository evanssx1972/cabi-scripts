#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only audit of the CABI AWS estate: Organization, IAM Identity Center,
    Control Tower and every member account you can reach through the access portal.

.DESCRIPTION
    Uses the AWS CLI v2 and your IAM Identity Center (SSO) sign-in.
    It makes NO changes to AWS. The only "write-like" call is asking IAM to
    generate a credential report, which is a standard audit step.

    Output: a timestamped folder of JSON + CSV files (summary CSVs in \summary)
    and a .zip of the same folder.

.PARAMETER SsoRegion
    The Identity Center home region (e.g. eu-west-2). Required.

.PARAMETER Regions
    Regions to inventory resources in. Default = every region enabled in the account.
    Narrow it to speed things up, e.g. -Regions eu-west-2,eu-west-1

.EXAMPLE
    .\aws-audit.ps1 -SsoRegion eu-west-2

.EXAMPLE
    .\aws-audit.ps1 -SsoRegion eu-west-2 -Regions eu-west-2,eu-west-1,us-east-1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string] $SsoRegion,
    [string]   $SsoSession         = 'cabi',
    [string]   $ManagementProfile  = 'cabi-mgmt',
    [string]   $ControlTowerRegion = '',
    [string[]] $Regions,
    [string]   $OutDir = (Join-Path (Get-Location) ('aws-audit-' + (Get-Date -Format 'yyyyMMdd-HHmm')))
)

$ErrorActionPreference = 'Continue'
$env:AWS_PAGER = ''
if (-not $ControlTowerRegion) { $ControlTowerRegion = $SsoRegion }
$mp = $ManagementProfile
$script:Problems = New-Object System.Collections.Generic.List[object]

# ---------------------------------------------------------------- helpers
function Invoke-Aws {
    param(
        [Parameter(Mandatory = $true, Position = 0)] [string[]] $Cmd,
        [string] $AwsProfile,
        [string] $Region,
        [switch] $Quiet
    )
    $all = @($Cmd) + @('--output', 'json')
    if ($AwsProfile) { $all += @('--profile', $AwsProfile) }
    if ($Region)     { $all += @('--region',  $Region) }
    $errFile = [System.IO.Path]::GetTempFileName()
    $out  = & aws @all 2> $errFile
    $code = $LASTEXITCODE
    $err  = (Get-Content $errFile -Raw -ErrorAction SilentlyContinue)
    Remove-Item $errFile -ErrorAction SilentlyContinue
    if ($code -ne 0) {
        $msg = ("$err").Trim()
        $script:Problems.Add([pscustomobject]@{ Profile = $AwsProfile; Region = $Region; Command = ($Cmd -join ' '); Error = $msg })
        if (-not $Quiet) { Write-Warning ("aws {0} [{1} {2}] failed: {3}" -f ($Cmd -join ' '), $AwsProfile, $Region, $msg) }
        return $null
    }
    $text = ($out | Out-String).Trim()
    if (-not $text) { return $null }
    return ($text | ConvertFrom-Json)
}

function Get-OutPath([string] $RelPath) {
    $path = Join-Path $OutDir $RelPath
    $dir  = Split-Path $path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    return $path
}
function Save-Json($Object, [string] $RelPath) {
    ConvertTo-Json -InputObject $Object -Depth 30 | Set-Content -Path (Get-OutPath $RelPath) -Encoding UTF8
}
function Save-Csv($Rows, [string] $RelPath) {
    $p = Get-OutPath $RelPath
    $items = @(foreach ($x in $Rows) { if ($null -ne $x) { $x } })
    if ($items.Count -gt 0) { $items | Export-Csv -Path $p -NoTypeInformation -Encoding UTF8 }
    else { Set-Content -Path $p -Value '(none found)' -Encoding UTF8 }
}
function Safe([string] $s) { return ($s -replace '[^\w\-]', '_') }
function NewList { return ,(New-Object System.Collections.Generic.List[object]) }

# ---------------------------------------------------------------- pre-flight
if (-not (Get-Command aws -ErrorAction SilentlyContinue)) {
    throw 'AWS CLI v2 not found. Install it (winget install -e --id Amazon.AWSCLI), then open a NEW PowerShell window.'
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
Write-Host "Output folder: $OutDir" -ForegroundColor Cyan

$me = Invoke-Aws @('sts', 'get-caller-identity') -AwsProfile $mp -Quiet
if (-not $me) {
    Write-Host 'Not signed in (or session expired) - a browser window will open to sign in...' -ForegroundColor Yellow
    & aws sso login --sso-session $SsoSession
    $me = Invoke-Aws @('sts', 'get-caller-identity') -AwsProfile $mp
    if (-not $me) { throw "Cannot authenticate with profile '$mp'. Run 'aws configure sso' first (see instructions)." }
}
Write-Host "Signed in as $($me.Arn)" -ForegroundColor Green

if (-not $Regions) {
    $Regions = @((Invoke-Aws @('ec2', 'describe-regions') -AwsProfile $mp -Region $SsoRegion).Regions.RegionName | Sort-Object)
}
Write-Host ("Regions to inventory: {0}" -f ($Regions -join ', '))

# ---------------------------------------------------------------- 1. Organization
Write-Host "`n== 1. AWS Organization ==" -ForegroundColor Cyan
$org = (Invoke-Aws @('organizations', 'describe-organization') -AwsProfile $mp).Organization
Save-Json $org 'organization/organization.json'

$accounts = @((Invoke-Aws @('organizations', 'list-accounts') -AwsProfile $mp).Accounts)
Save-Json $accounts 'organization/accounts.json'
$orgAccountIds = @($accounts | ForEach-Object { $_.Id })
$acctName = @{}; foreach ($a in $accounts) { $acctName[$a.Id] = $a.Name }

$roots = @((Invoke-Aws @('organizations', 'list-roots') -AwsProfile $mp).Roots)
Save-Json $roots 'organization/roots.json'

$ouRows = NewList   # account -> OU placement
$ouList = NewList   # every OU
function Get-OuTree([string] $ParentId, [string] $Path) {
    $accs = (Invoke-Aws @('organizations', 'list-accounts-for-parent', '--parent-id', $ParentId) -AwsProfile $mp).Accounts
    foreach ($a in @($accs)) { if ($a) {
        $ouRows.Add([pscustomobject]@{ OUPath = $Path; AccountName = $a.Name; AccountId = $a.Id; Email = $a.Email; Status = $a.Status; JoinedMethod = $a.JoinedMethod; Joined = $a.JoinedTimestamp })
    } }
    $ous = (Invoke-Aws @('organizations', 'list-organizational-units-for-parent', '--parent-id', $ParentId) -AwsProfile $mp).OrganizationalUnits
    foreach ($ou in @($ous)) { if ($ou) {
        $p = "$Path/$($ou.Name)"
        $ouList.Add([pscustomobject]@{ Path = $p; Id = $ou.Id; Arn = $ou.Arn })
        Get-OuTree -ParentId $ou.Id -Path $p
    } }
}
foreach ($r in $roots) { Get-OuTree -ParentId $r.Id -Path 'Root' }
Save-Csv $ouRows 'summary/01-accounts-and-OUs.csv'
Save-Csv $ouList 'organization/ou-list.csv'

# Service control policies
$scpRows = NewList
$pols = (Invoke-Aws @('organizations', 'list-policies', '--filter', 'SERVICE_CONTROL_POLICY') -AwsProfile $mp).Policies
foreach ($p in @($pols)) { if ($p) {
    $d = (Invoke-Aws @('organizations', 'describe-policy', '--policy-id', $p.Id) -AwsProfile $mp).Policy
    $t = (Invoke-Aws @('organizations', 'list-targets-for-policy', '--policy-id', $p.Id) -AwsProfile $mp).Targets
    Save-Json ([pscustomobject]@{ Policy = $d; Targets = $t }) ("organization/scp/{0}.json" -f (Safe $p.Name))
    $scpRows.Add([pscustomobject]@{
        Name = $p.Name; Id = $p.Id; AwsManaged = $p.AwsManaged; Description = $p.Description
        AttachedTo = ((@($t) | Where-Object { $_ } | ForEach-Object { "$($_.Type):$($_.Name)" }) -join '; ')
    })
} }
Save-Csv $scpRows 'summary/02-service-control-policies.csv'

Save-Json (Invoke-Aws @('organizations', 'list-delegated-administrators') -AwsProfile $mp).DelegatedAdministrators 'organization/delegated-administrators.json'
Save-Json (Invoke-Aws @('organizations', 'list-aws-service-access-for-organization') -AwsProfile $mp).EnabledServicePrincipals 'organization/trusted-services.json'

# ---------------------------------------------------------------- 2. IAM Identity Center
Write-Host "`n== 2. IAM Identity Center ($SsoRegion) ==" -ForegroundColor Cyan
$inst = @((Invoke-Aws @('sso-admin', 'list-instances') -AwsProfile $mp -Region $SsoRegion).Instances) | Select-Object -First 1
if (-not $inst) {
    Write-Warning "No Identity Center instance found in $SsoRegion. Check the home region and re-run with the right -SsoRegion."
} else {
    $ia = $inst.InstanceArn; $isid = $inst.IdentityStoreId
    Save-Json $inst 'identity-center/instance.json'

    $users  = @((Invoke-Aws @('identitystore', 'list-users',  '--identity-store-id', $isid) -AwsProfile $mp -Region $SsoRegion).Users)
    $groups = @((Invoke-Aws @('identitystore', 'list-groups', '--identity-store-id', $isid) -AwsProfile $mp -Region $SsoRegion).Groups)
    Save-Json $users  'identity-center/users.json'
    Save-Json $groups 'identity-center/groups.json'

    $userById = @{}; foreach ($u in $users) { if ($u) { $userById[$u.UserId] = $u } }
    $groupById = @{}; foreach ($g in $groups) { if ($g) { $groupById[$g.GroupId] = $g } }

    $userRows = foreach ($u in $users) { if ($u) {
        $email = (@($u.Emails) | Where-Object { $_.Primary } | Select-Object -First 1).Value
        if (-not $email) { $email = (@($u.Emails) | Select-Object -First 1).Value }
        [pscustomobject]@{ UserName = $u.UserName; DisplayName = $u.DisplayName; Email = $email; SyncedFromExternalIdP = [bool]$u.ExternalIds }
    } }
    Save-Csv $userRows 'summary/03-identity-center-users.csv'

    $groupMembers = @{}
    $memberRows = NewList
    foreach ($g in $groups) { if ($g) {
        $mem = (Invoke-Aws @('identitystore', 'list-group-memberships', '--identity-store-id', $isid, '--group-id', $g.GroupId) -AwsProfile $mp -Region $SsoRegion).GroupMemberships
        $names = @()
        foreach ($m in @($mem)) { if ($m) {
            $u = $userById[$m.MemberId.UserId]
            $un = if ($u) { $u.UserName } else { $m.MemberId.UserId }
            $names += $un
            $memberRows.Add([pscustomobject]@{ Group = $g.DisplayName; GroupDescription = $g.Description; UserName = $un; DisplayName = $u.DisplayName })
        } }
        $groupMembers[$g.GroupId] = $names
        if ($names.Count -eq 0) { $memberRows.Add([pscustomobject]@{ Group = $g.DisplayName; GroupDescription = $g.Description; UserName = '(no members)'; DisplayName = '' }) }
    } }
    Save-Csv $memberRows 'summary/04-identity-center-group-members.csv'

    # Permission sets
    $psName = @{}
    $psRows = NewList
    $psArns = (Invoke-Aws @('sso-admin', 'list-permission-sets', '--instance-arn', $ia) -AwsProfile $mp -Region $SsoRegion).PermissionSets
    foreach ($arn in @($psArns)) { if ($arn) {
        $d   = (Invoke-Aws @('sso-admin', 'describe-permission-set', '--instance-arn', $ia, '--permission-set-arn', $arn) -AwsProfile $mp -Region $SsoRegion).PermissionSet
        $mgd = (Invoke-Aws @('sso-admin', 'list-managed-policies-in-permission-set', '--instance-arn', $ia, '--permission-set-arn', $arn) -AwsProfile $mp -Region $SsoRegion).AttachedManagedPolicies
        $cus = (Invoke-Aws @('sso-admin', 'list-customer-managed-policy-references-in-permission-set', '--instance-arn', $ia, '--permission-set-arn', $arn) -AwsProfile $mp -Region $SsoRegion).CustomerManagedPolicyReferences
        $inl = (Invoke-Aws @('sso-admin', 'get-inline-policy-for-permission-set', '--instance-arn', $ia, '--permission-set-arn', $arn) -AwsProfile $mp -Region $SsoRegion).InlinePolicy
        $psName[$arn] = $d.Name
        Save-Json ([pscustomobject]@{ PermissionSet = $d; ManagedPolicies = $mgd; CustomerManagedPolicies = $cus; InlinePolicy = $inl }) ("identity-center/permission-sets/{0}.json" -f (Safe $d.Name))
        $psRows.Add([pscustomobject]@{
            Name = $d.Name; Description = $d.Description; SessionDuration = $d.SessionDuration
            AwsManagedPolicies = ((@($mgd) | Where-Object { $_ } | ForEach-Object { $_.Name }) -join '; ')
            CustomerManagedPolicies = ((@($cus) | Where-Object { $_ } | ForEach-Object { $_.Name }) -join '; ')
            HasInlinePolicy = [bool]$inl
        })
    } }
    Save-Csv $psRows 'summary/05-permission-sets.csv'

    # Who has access to which account
    $assignRows = NewList
    $effectiveRows = NewList
    foreach ($a in $accounts) {
        $prov = (Invoke-Aws @('sso-admin', 'list-permission-sets-provisioned-to-account', '--instance-arn', $ia, '--account-id', $a.Id) -AwsProfile $mp -Region $SsoRegion).PermissionSets
        foreach ($arn in @($prov)) { if ($arn) {
            $as = (Invoke-Aws @('sso-admin', 'list-account-assignments', '--instance-arn', $ia, '--account-id', $a.Id, '--permission-set-arn', $arn) -AwsProfile $mp -Region $SsoRegion).AccountAssignments
            foreach ($x in @($as)) { if ($x) {
                if ($x.PrincipalType -eq 'GROUP') {
                    $pn = $groupById[$x.PrincipalId].DisplayName
                    foreach ($un in @($groupMembers[$x.PrincipalId])) { if ($un) {
                        $effectiveRows.Add([pscustomobject]@{ UserName = $un; AccountName = $a.Name; AccountId = $a.Id; PermissionSet = $psName[$arn]; Via = "group: $pn" })
                    } }
                } else {
                    $pn = $userById[$x.PrincipalId].UserName
                    $effectiveRows.Add([pscustomobject]@{ UserName = $pn; AccountName = $a.Name; AccountId = $a.Id; PermissionSet = $psName[$arn]; Via = 'direct' })
                }
                if (-not $pn) { $pn = $x.PrincipalId }
                $assignRows.Add([pscustomobject]@{ AccountName = $a.Name; AccountId = $a.Id; PermissionSet = $psName[$arn]; PrincipalType = $x.PrincipalType; Principal = $pn })
            } }
        } }
    }
    Save-Csv $assignRows 'summary/06-account-assignments.csv'
    Save-Csv ($effectiveRows | Sort-Object UserName, AccountName, PermissionSet) 'summary/07-effective-access-by-user.csv'
}

# ---------------------------------------------------------------- 3. Control Tower
Write-Host "`n== 3. Control Tower ($ControlTowerRegion) ==" -ForegroundColor Cyan
$lzs = (Invoke-Aws @('controltower', 'list-landing-zones') -AwsProfile $mp -Region $ControlTowerRegion -Quiet).landingZones
if (-not $lzs) { Write-Host '  No Control Tower landing zone found (or no permission / different region).' }
foreach ($lz in @($lzs)) { if ($lz) {
    Save-Json (Invoke-Aws @('controltower', 'get-landing-zone', '--landing-zone-identifier', $lz.arn) -AwsProfile $mp -Region $ControlTowerRegion).landingZone 'control-tower/landing-zone.json'
} }
$ctlRows = NewList
if ($lzs) {
    foreach ($ou in $ouList) {
        $ctl = (Invoke-Aws @('controltower', 'list-enabled-controls', '--target-identifier', $ou.Arn) -AwsProfile $mp -Region $ControlTowerRegion -Quiet).enabledControls
        foreach ($c in @($ctl)) { if ($c) {
            $ctlRows.Add([pscustomobject]@{ OU = $ou.Path; Control = ($c.controlIdentifier -split '/')[-1]; ControlArn = $c.controlIdentifier; Status = $c.statusSummary.status; Drift = $c.driftStatusSummary.driftStatus })
        } }
    }
}
Save-Csv $ctlRows 'summary/08-control-tower-controls.csv'

# ---------------------------------------------------------------- 4. Cost (last 3 full months)
Write-Host "`n== 4. Cost overview ==" -ForegroundColor Cyan
$first = Get-Date -Day 1
$end   = $first.ToString('yyyy-MM-dd')
$start = $first.AddMonths(-3).ToString('yyyy-MM-dd')
$lastM = $first.AddMonths(-1).ToString('yyyy-MM-dd')
$costRows = NewList
$ce = Invoke-Aws @('ce', 'get-cost-and-usage', '--time-period', "Start=$start,End=$end", '--granularity', 'MONTHLY', '--metrics', 'UnblendedCost', '--group-by', 'Type=DIMENSION,Key=LINKED_ACCOUNT') -AwsProfile $mp -Region 'us-east-1'
foreach ($rt in @($ce.ResultsByTime)) { foreach ($g in @($rt.Groups)) { if ($g) {
    $costRows.Add([pscustomobject]@{ Month = $rt.TimePeriod.Start; AccountId = $g.Keys[0]; AccountName = $acctName[$g.Keys[0]]; Cost = [math]::Round([double]$g.Metrics.UnblendedCost.Amount, 2); Currency = $g.Metrics.UnblendedCost.Unit })
} } }
Save-Csv $costRows 'summary/09-cost-by-account.csv'
$svcRows = NewList
$ce2 = Invoke-Aws @('ce', 'get-cost-and-usage', '--time-period', "Start=$lastM,End=$end", '--granularity', 'MONTHLY', '--metrics', 'UnblendedCost', '--group-by', 'Type=DIMENSION,Key=LINKED_ACCOUNT', 'Type=DIMENSION,Key=SERVICE') -AwsProfile $mp -Region 'us-east-1'
foreach ($rt in @($ce2.ResultsByTime)) { foreach ($g in @($rt.Groups)) { if ($g) {
    $amt = [math]::Round([double]$g.Metrics.UnblendedCost.Amount, 2)
    if ($amt -ne 0) { $svcRows.Add([pscustomobject]@{ Month = $rt.TimePeriod.Start; AccountName = $acctName[$g.Keys[0]]; Service = $g.Keys[1]; Cost = $amt; Currency = $g.Metrics.UnblendedCost.Unit }) }
} } }
Save-Csv ($svcRows | Sort-Object AccountName, @{ Expression = 'Cost'; Descending = $true }) 'summary/10-cost-by-service-last-month.csv'

# ---------------------------------------------------------------- 5. Build a profile per member account
Write-Host "`n== 5. Setting up a CLI profile for each account you can reach ==" -ForegroundColor Cyan
$cacheDir = Join-Path $HOME '.aws\sso\cache'
$token = Get-ChildItem $cacheDir -Filter *.json -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending |
    ForEach-Object { try { Get-Content $_.FullName -Raw | ConvertFrom-Json } catch { $null } } |
    Where-Object { $_ -and $_.accessToken -and $_.expiresAt -and (([datetime]$_.expiresAt).ToUniversalTime() -gt [datetime]::UtcNow) } |
    Select-Object -First 1

$targets = NewList
if (-not $token) {
    Write-Warning 'Could not find a valid SSO token in the cache - only the management account will be audited.'
    $targets.Add([pscustomobject]@{ AccountName = $acctName[$me.Account]; AccountId = $me.Account; Role = '(management profile)'; Profile = $mp })
} else {
    $portalAccounts = (Invoke-Aws @('sso', 'list-accounts', '--access-token', $token.accessToken) -Region $SsoRegion).accountList
    foreach ($pa in @($portalAccounts)) { if ($pa) {
        $roles = @((Invoke-Aws @('sso', 'list-account-roles', '--access-token', $token.accessToken, '--account-id', $pa.accountId) -Region $SsoRegion).roleList | ForEach-Object { $_.roleName })
        $pick = $null
        foreach ($pattern in @('ReadOnly', 'ViewOnly', 'SecurityAudit', 'Audit', 'Admin')) {
            $pick = $roles | Where-Object { $_ -match $pattern } | Select-Object -First 1
            if ($pick) { break }
        }
        if (-not $pick) { $pick = $roles | Select-Object -First 1 }
        if (-not $pick) { Write-Warning "No role available for $($pa.accountName)"; continue }
        $pn = "cabi-audit-$($pa.accountId)"
        & aws configure set sso_session    $SsoSession    --profile $pn
        & aws configure set sso_account_id $pa.accountId  --profile $pn
        & aws configure set sso_role_name  $pick          --profile $pn
        & aws configure set region         $SsoRegion     --profile $pn
        & aws configure set output         json           --profile $pn
        Write-Host ("  {0,-20} {1}  using role {2}" -f $pa.accountName, $pa.accountId, $pick)
        $targets.Add([pscustomobject]@{ AccountName = $pa.accountName; AccountId = $pa.accountId; Role = $pick; Profile = $pn })
    } }
}
Save-Csv $targets 'summary/00-accounts-audited.csv'

# ---------------------------------------------------------------- 6. Per-account audit
$allIamUsers = NewList; $rootRows = NewList; $roleRows = NewList; $trailRows = NewList
$bucketRows  = NewList; $ec2Rows  = NewList; $vpcRows  = NewList; $rdsRows  = NewList
$lambdaRows  = NewList; $regionRows = NewList

foreach ($t in $targets) {
    $p = $t.Profile
    $base = "accounts/{0}-{1}" -f (Safe $t.AccountName), $t.AccountId
    Write-Host "`n== 6. Account $($t.AccountName) ($($t.AccountId)) ==" -ForegroundColor Cyan
    $id = Invoke-Aws @('sts', 'get-caller-identity') -AwsProfile $p
    if (-not $id) { Write-Warning "  Could not sign in to $($t.AccountName) - skipping."; continue }

    # --- IAM
    Write-Host '  IAM...'
    Save-Json (Invoke-Aws @('iam', 'list-account-aliases') -AwsProfile $p).AccountAliases "$base/iam/account-aliases.json"
    Save-Json (Invoke-Aws @('iam', 'get-account-summary') -AwsProfile $p).SummaryMap "$base/iam/account-summary.json"
    $pwp = (Invoke-Aws @('iam', 'get-account-password-policy') -AwsProfile $p -Quiet).PasswordPolicy
    Save-Json $pwp "$base/iam/password-policy.json"
    Save-Json (Invoke-Aws @('iam', 'list-saml-providers') -AwsProfile $p).SAMLProviderList "$base/iam/saml-providers.json"
    Save-Json (Invoke-Aws @('iam', 'list-open-id-connect-providers') -AwsProfile $p).OpenIDConnectProviderList "$base/iam/oidc-providers.json"

    $state = ''
    for ($i = 0; $i -lt 10 -and $state -ne 'COMPLETE'; $i++) {
        $state = (Invoke-Aws @('iam', 'generate-credential-report') -AwsProfile $p -Quiet).State
        if ($state -ne 'COMPLETE') { Start-Sleep -Seconds 3 }
    }
    $cred = @()
    $cr = Invoke-Aws @('iam', 'get-credential-report') -AwsProfile $p -Quiet
    if ($cr -and $cr.Content) {
        $csvText = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($cr.Content))
        Set-Content -Path (Get-OutPath "$base/iam/credential-report.csv") -Value $csvText -Encoding UTF8
        $cred = @(($csvText -split "\r?\n") | Where-Object { $_ } | ConvertFrom-Csv)
    }
    $root = $cred | Where-Object { $_.user -eq '<root_account>' } | Select-Object -First 1
    $rootRows.Add([pscustomobject]@{
        AccountName = $t.AccountName; AccountId = $t.AccountId
        RootMFA = $root.mfa_active; RootPasswordLastUsed = $root.password_last_used
        RootAccessKey1Active = $root.access_key_1_active; RootAccessKey2Active = $root.access_key_2_active
        PasswordPolicySet = [bool]$pwp
    })

    $iamUsers = (Invoke-Aws @('iam', 'list-users') -AwsProfile $p).Users
    foreach ($u in @($iamUsers)) { if ($u) {
        $c = $cred | Where-Object { $_.user -eq $u.UserName } | Select-Object -First 1
        $grp = (Invoke-Aws @('iam', 'list-groups-for-user', '--user-name', $u.UserName) -AwsProfile $p).Groups
        $att = (Invoke-Aws @('iam', 'list-attached-user-policies', '--user-name', $u.UserName) -AwsProfile $p).AttachedPolicies
        $inl = (Invoke-Aws @('iam', 'list-user-policies', '--user-name', $u.UserName) -AwsProfile $p).PolicyNames
        $allIamUsers.Add([pscustomobject]@{
            AccountName = $t.AccountName; UserName = $u.UserName; Created = $u.CreateDate
            ConsoleAccess = $c.password_enabled; PasswordLastUsed = $c.password_last_used; MFA = $c.mfa_active
            Key1Active = $c.access_key_1_active; Key1LastRotated = $c.access_key_1_last_rotated; Key1LastUsed = $c.access_key_1_last_used_date
            Key2Active = $c.access_key_2_active; Key2LastRotated = $c.access_key_2_last_rotated; Key2LastUsed = $c.access_key_2_last_used_date
            Groups = ((@($grp) | Where-Object { $_ } | ForEach-Object { $_.GroupName }) -join '; ')
            AttachedPolicies = ((@($att) | Where-Object { $_ } | ForEach-Object { $_.PolicyName }) -join '; ')
            InlinePolicies = (@($inl) -join '; ')
        })
    } }
    Save-Json (Invoke-Aws @('iam', 'list-groups') -AwsProfile $p).Groups "$base/iam/groups.json"

    $roles = (Invoke-Aws @('iam', 'list-roles') -AwsProfile $p).Roles
    Save-Json $roles "$base/iam/roles.json"
    foreach ($r in @($roles)) { if ($r) {
        $prin = @()
        foreach ($s in @($r.AssumeRolePolicyDocument.Statement)) {
            if ($s.Principal -is [string]) { $prin += "Any:$($s.Principal)"; continue }
            foreach ($k in @('AWS', 'Service', 'Federated')) {
                foreach ($v in @($s.Principal.$k)) { if ($v) { $prin += "${k}:$v" } }
            }
        }
        $ext = @()
        foreach ($x in $prin) {
            if ($x -match '^AWS:(arn:aws:iam::)?(\d{12})') { if ($orgAccountIds -notcontains $Matches[2]) { $ext += $Matches[2] } }
            elseif ($x -eq 'AWS:*' -or $x -eq 'Any:*') { $ext += 'ANYONE (*)' }
        }
        $kind = if ($r.Path -like '/aws-service-role/*') { 'AWS service-linked' }
                elseif ($r.RoleName -like 'AWSReservedSSO_*') { 'Identity Center' }
                elseif ($r.RoleName -like 'AWSControlTower*' -or $r.RoleName -like 'aws-controltower-*') { 'Control Tower' }
                else { 'Custom' }
        $roleRows.Add([pscustomobject]@{
            AccountName = $t.AccountName; RoleName = $r.RoleName; Kind = $kind; Path = $r.Path; Created = $r.CreateDate
            TrustedBy = ($prin -join '; '); ExternalAccounts = (($ext | Select-Object -Unique) -join '; '); Description = $r.Description
        })
    } }

    # --- CloudTrail
    Write-Host '  CloudTrail...'
    $trails = (Invoke-Aws @('cloudtrail', 'describe-trails') -AwsProfile $p -Region $SsoRegion).trailList
    foreach ($tr in @($trails)) { if ($tr) {
        $st = Invoke-Aws @('cloudtrail', 'get-trail-status', '--name', $tr.TrailARN) -AwsProfile $p -Region $tr.HomeRegion -Quiet
        $trailRows.Add([pscustomobject]@{
            AccountName = $t.AccountName; Trail = $tr.Name; HomeRegion = $tr.HomeRegion; MultiRegion = $tr.IsMultiRegionTrail
            OrganizationTrail = $tr.IsOrganizationTrail; S3Bucket = $tr.S3BucketName; IsLogging = $st.IsLogging; LatestDelivery = $st.LatestDeliveryTime
        })
    } }

    # --- S3
    Write-Host '  S3...'
    $buckets = (Invoke-Aws @('s3api', 'list-buckets') -AwsProfile $p).Buckets
    foreach ($b in @($buckets)) { if ($b) {
        $loc = (Invoke-Aws @('s3api', 'get-bucket-location', '--bucket', $b.Name) -AwsProfile $p -Quiet).LocationConstraint
        if (-not $loc) { $loc = 'us-east-1' } elseif ($loc -eq 'EU') { $loc = 'eu-west-1' }
        $pab = (Invoke-Aws @('s3api', 'get-public-access-block', '--bucket', $b.Name) -AwsProfile $p -Region $loc -Quiet).PublicAccessBlockConfiguration
        $enc = (Invoke-Aws @('s3api', 'get-bucket-encryption', '--bucket', $b.Name) -AwsProfile $p -Region $loc -Quiet).ServerSideEncryptionConfiguration
        $ver = (Invoke-Aws @('s3api', 'get-bucket-versioning', '--bucket', $b.Name) -AwsProfile $p -Region $loc -Quiet).Status
        $pub = (Invoke-Aws @('s3api', 'get-bucket-policy-status', '--bucket', $b.Name) -AwsProfile $p -Region $loc -Quiet).PolicyStatus.IsPublic
        $allBlocked = [bool]($pab -and $pab.BlockPublicAcls -and $pab.IgnorePublicAcls -and $pab.BlockPublicPolicy -and $pab.RestrictPublicBuckets)
        $bucketRows.Add([pscustomobject]@{
            AccountName = $t.AccountName; Bucket = $b.Name; Region = $loc; Created = $b.CreationDate
            PublicAccessFullyBlocked = $allBlocked; PublicViaPolicy = [bool]$pub
            Encryption = (@($enc.Rules) | Select-Object -First 1).ApplyServerSideEncryptionByDefault.SSEAlgorithm
            Versioning = $(if ($ver) { $ver } else { 'Never enabled' })
        })
    } }

    # --- Regional resources
    foreach ($rg in $Regions) {
        Write-Host "  $rg..."
        $inst = @((Invoke-Aws @('ec2', 'describe-instances') -AwsProfile $p -Region $rg -Quiet).Reservations | ForEach-Object { $_.Instances })
        foreach ($i in $inst) { if ($i) {
            $ec2Rows.Add([pscustomobject]@{
                AccountName = $t.AccountName; Region = $rg; InstanceId = $i.InstanceId
                Name = (@($i.Tags) | Where-Object { $_.Key -eq 'Name' } | Select-Object -First 1).Value
                Type = $i.InstanceType; State = $i.State.Name; Platform = $i.PlatformDetails
                PrivateIp = $i.PrivateIpAddress; PublicIp = $i.PublicIpAddress; VpcId = $i.VpcId; Launched = $i.LaunchTime
            })
        } }
        $vpcs = @((Invoke-Aws @('ec2', 'describe-vpcs') -AwsProfile $p -Region $rg -Quiet).Vpcs)
        foreach ($v in $vpcs) { if ($v) {
            $vpcRows.Add([pscustomobject]@{
                AccountName = $t.AccountName; Region = $rg; VpcId = $v.VpcId; Cidr = $v.CidrBlock; IsDefault = $v.IsDefault
                Name = (@($v.Tags) | Where-Object { $_.Key -eq 'Name' } | Select-Object -First 1).Value
            })
        } }
        $dbs = @((Invoke-Aws @('rds', 'describe-db-instances') -AwsProfile $p -Region $rg -Quiet).DBInstances)
        foreach ($d in $dbs) { if ($d) {
            $rdsRows.Add([pscustomobject]@{
                AccountName = $t.AccountName; Region = $rg; Identifier = $d.DBInstanceIdentifier; Engine = "$($d.Engine) $($d.EngineVersion)"
                Class = $d.DBInstanceClass; MultiAZ = $d.MultiAZ; PubliclyAccessible = $d.PubliclyAccessible; Encrypted = $d.StorageEncrypted; Status = $d.DBInstanceStatus
            })
        } }
        $fns = @((Invoke-Aws @('lambda', 'list-functions') -AwsProfile $p -Region $rg -Quiet).Functions)
        foreach ($f in $fns) { if ($f) {
            $lambdaRows.Add([pscustomobject]@{ AccountName = $t.AccountName; Region = $rg; Function = $f.FunctionName; Runtime = $f.Runtime; LastModified = $f.LastModified })
        } }
        $eks = @((Invoke-Aws @('eks', 'list-clusters') -AwsProfile $p -Region $rg -Quiet).clusters | Where-Object { $_ })
        $gd  = @((Invoke-Aws @('guardduty', 'list-detectors') -AwsProfile $p -Region $rg -Quiet).DetectorIds | Where-Object { $_ })
        $cfg = @((Invoke-Aws @('configservice', 'describe-configuration-recorder-status') -AwsProfile $p -Region $rg -Quiet).ConfigurationRecordersStatus | Where-Object { $_ })
        $sh  = Invoke-Aws @('securityhub', 'describe-hub') -AwsProfile $p -Region $rg -Quiet

        $realVpcs = @($vpcs | Where-Object { $_ -and -not $_.IsDefault })
        $regionRows.Add([pscustomobject]@{
            AccountName = $t.AccountName; Region = $rg
            EC2 = @($inst | Where-Object { $_ }).Count; NonDefaultVPCs = $realVpcs.Count; RDS = @($dbs | Where-Object { $_ }).Count
            Lambda = @($fns | Where-Object { $_ }).Count; EKS = ($eks -join '; ')
            GuardDuty = ($gd.Count -gt 0); ConfigRecording = [bool](@($cfg | Where-Object { $_.recording }).Count); SecurityHub = [bool]$sh
        })
    }
}

# ---------------------------------------------------------------- write summaries
Save-Csv $rootRows     'summary/11-root-user-and-password-policy.csv'
Save-Csv $allIamUsers  'summary/12-iam-users-all-accounts.csv'
Save-Csv $roleRows     'summary/13-iam-roles-all-accounts.csv'
Save-Csv ($roleRows | Where-Object { $_.ExternalAccounts }) 'summary/14-roles-trusting-outside-accounts.csv'
Save-Csv $trailRows    'summary/15-cloudtrail.csv'
Save-Csv $bucketRows   'summary/16-s3-buckets.csv'
Save-Csv $regionRows   'summary/17-security-services-and-resource-counts-by-region.csv'
Save-Csv $ec2Rows      'summary/18-ec2-instances.csv'
Save-Csv $vpcRows      'summary/19-vpcs.csv'
Save-Csv $rdsRows      'summary/20-rds-databases.csv'
Save-Csv $lambdaRows   'summary/21-lambda-functions.csv'
Save-Csv $script:Problems 'summary/99-errors-and-access-denied.csv'

$zip = "$OutDir.zip"
if (Test-Path $zip) { Remove-Item $zip -Force }
Compress-Archive -Path (Join-Path $OutDir '*') -DestinationPath $zip

Write-Host "`nDone." -ForegroundColor Green
Write-Host ("  Accounts audited : {0}" -f $targets.Count)
Write-Host ("  IAM users found  : {0}" -f $allIamUsers.Count)
Write-Host ("  EC2 instances    : {0}" -f $ec2Rows.Count)
Write-Host ("  S3 buckets       : {0}" -f $bucketRows.Count)
Write-Host ("  Calls that failed: {0} (see summary\99-errors-and-access-denied.csv; 'not enabled' errors are normal)" -f $script:Problems.Count)
Write-Host "`nFolder: $OutDir"
Write-Host "Zip   : $zip" -ForegroundColor Cyan
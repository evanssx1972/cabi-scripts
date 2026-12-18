<#
.SYNOPSIS
  READ-ONLY: who is trying to get into Microsoft 365 / Azure with PowerShell and other command-line tools, and did they get in?
.DESCRIPTION
  Reads Entra ID sign-in logs (Microsoft Graph) for the tools attackers use to script access:
    Azure AD PowerShell, Azure PowerShell (Az), Azure CLI, Microsoft Graph PowerShell (Graph Command Line Tools),
    Exchange Online PowerShell, and (with -IncludePortal) the Azure Portal.
  Every sign-in is sorted into:
    SUCCESS         - got in
    PASSWORD RIGHT  - password accepted, then stopped by MFA / Conditional Access (the password is known!)
    blocked         - locked out / malicious IP (50053)
    wrong password  - 50126
    other           - unknown user, disabled account, etc.
  Then it reports: totals per tool, per day, most-targeted accounts, source countries and IPs, and a RED list of
  SUCCESS / PASSWORD RIGHT sign-ins by anyone NOT in -KnownUsers (the people who should be using these tools)
  or from a country outside -AllowedCountries.

  Changes nothing. Signs in as you (pop-up). Needs Reports Reader, Security Reader or Global Reader.
  Sign-in logs go back 30 days with Entra ID P1/P2 (7 days without).
  First time only:   Install-Module Microsoft.Graph.Authentication, Microsoft.Graph.Reports -Scope CurrentUser
  For -IncludeNonInteractive also:   Install-Module Microsoft.Graph.Beta.Reports -Scope CurrentUser
.EXAMPLE
  .\Get-PowerShellSignIns.ps1                         # last 30 days, the command-line tools
  .\Get-PowerShellSignIns.ps1 -Days 7 -IncludePortal  # add the Azure Portal
  .\Get-PowerShellSignIns.ps1 -KnownUsers s.evans@cabi.org,s.steele@cabi.org
#>
[CmdletBinding()]
param(
    [int]$Days = 30,
    # people who legitimately use these tools - edit to match the team
    [string[]]$KnownUsers = @('s.evans@cabi.org', 's.steele@cabi.org', 'p.barton@cabi.org', 'm.sharma@cabi.org', 'j.brown@cabi.org', 'k.duffy@cabi.org'),
    [string[]]$AllowedCountries = @('GB'),
    [switch]$IncludePortal,
    [switch]$IncludeNonInteractive,
    [string]$OutDir = $(if (Test-Path 'C:\Scripts\SOC') { 'C:\Scripts\SOC\output' } else { Join-Path $PSScriptRoot 'output' })
)
$ErrorActionPreference = 'Stop'
Import-Module Microsoft.Graph.Reports -ErrorAction Stop
if (-not (Get-MgContext)) { Connect-MgGraph -Scopes 'AuditLog.Read.All', 'Directory.Read.All' -NoWelcome }

# Microsoft first-party app IDs (the same in every tenant)
$Apps = [ordered]@{
    '1b730954-1685-4b74-9bfd-dac224a7b894' = 'Azure AD PowerShell (MSOnline/AzureAD)'
    '1950a258-227b-4e31-a9cf-717495945fc2' = 'Azure PowerShell (Az)'
    '04b07795-8ddb-461a-bbee-02f9e1bf7b46' = 'Azure CLI'
    '14d82eec-204b-4c2f-b7e8-296a70dab67e' = 'Microsoft Graph PowerShell'
    'fb78d390-0c51-40cd-8e17-fdbfab77341b' = 'Exchange Online PowerShell'
}
if ($IncludePortal) { $Apps['c44b4083-3bb0-49c1-b47d-974e53cbdf3c'] = 'Azure Portal' }

$PasswordRight = @(50074, 50076, 50079, 50072, 500121, 50158, 53003, 530032, 50140, 50097, 50125, 50055, 53000, 53001, 50158)
$known = $KnownUsers | ForEach-Object { $_.ToLower() }
$since = (Get-Date).ToUniversalTime().AddDays(-$Days).ToString('yyyy-MM-ddTHH:mm:ssZ')

function Convert-SignIn($s, $type) {
    $code = [int]$s.Status.ErrorCode; $cc = "$($s.Location.CountryOrRegion)"; $u = "$($s.UserPrincipalName)".ToLower()
    $res = if ($code -eq 0) { 'SUCCESS' } elseif ($code -in $PasswordRight) { 'PASSWORD RIGHT' } elseif ($code -eq 50053) { 'blocked' } elseif ($code -eq 50126) { 'wrong password' } else { 'other' }
    $flag = ''
    if ($res -in 'SUCCESS', 'PASSWORD RIGHT') {
        $why = @(); if ($u -notin $known) { $why += 'not a known user' }; if ($cc -and $cc -notin $AllowedCountries) { $why += "country $cc" }
        if ($why) { $flag = $why -join ', ' }
    }
    [pscustomobject]@{
        TimeUTC = $s.CreatedDateTime.ToString('yyyy-MM-dd HH:mm'); Day = $s.CreatedDateTime.ToString('yyyy-MM-dd')
        Tool = $Apps["$($s.AppId)"]; User = $u; Result = $res; Code = $code; Reason = "$($s.Status.FailureReason)"
        Country = $cc; City = "$($s.Location.City)"; IP = "$($s.IpAddress)"; Type = $type
        CA = "$($s.ConditionalAccessStatus)"; Risk = "$($s.RiskLevelDuringSignIn)"; Flag = $flag
    }
}

$rows = [System.Collections.Generic.List[object]]::new()
foreach ($id in $Apps.Keys) {
    Write-Host "Reading $($Apps[$id]) (interactive, last $Days days) ..." -ForegroundColor DarkGray
    try {
        Get-MgAuditLogSignIn -All -Filter "appId eq '$id' and createdDateTime ge $since" -ErrorAction Stop |
            ForEach-Object { $rows.Add((Convert-SignIn $_ 'interactive')) }
    } catch { Write-Warning "$($Apps[$id]): $($_.Exception.Message)" }
    if ($IncludeNonInteractive) {
        try {
            Import-Module Microsoft.Graph.Beta.Reports -ErrorAction Stop
            Write-Host "Reading $($Apps[$id]) (non-interactive) ..." -ForegroundColor DarkGray
            Get-MgBetaAuditLogSignIn -All -Filter "appId eq '$id' and createdDateTime ge $since and signInEventTypes/any(t: t eq 'nonInteractiveUser')" -ErrorAction Stop |
                ForEach-Object { $rows.Add((Convert-SignIn $_ 'non-interactive')) }
        } catch { Write-Warning "$($Apps[$id]) non-interactive: $($_.Exception.Message)" }
    }
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$csv = Join-Path $OutDir ("powershell-signins-{0:yyyyMMdd-HHmm}.csv" -f (Get-Date))
$rows | Export-Csv $csv -NoTypeInformation
if (-not $rows.Count) { Write-Host "No sign-ins to these tools in the last $Days days." -ForegroundColor Green; return }
$W = 220
function Count($g, $r) { @($g | Where-Object Result -eq $r).Count }

Write-Host "`n== 1. Per tool, last $Days days ($($rows.Count) sign-ins)" -ForegroundColor Cyan
$rows | Group-Object Tool | ForEach-Object { $g = $_.Group
    [pscustomobject]@{ Tool = $_.Name; Attempts = $g.Count; Success = (Count $g 'SUCCESS'); 'Pwd right' = (Count $g 'PASSWORD RIGHT')
        Blocked = (Count $g 'blocked'); 'Wrong pwd' = (Count $g 'wrong password'); Other = (Count $g 'other')
        Accounts = @($g.User | Sort-Object -Unique).Count; IPs = @($g.IP | Sort-Object -Unique).Count
        'Not GB' = @($g | Where-Object { $_.Country -and $_.Country -notin $AllowedCountries }).Count } } |
    Sort-Object Attempts -Descending | Format-Table -AutoSize | Out-String -Width $W | Write-Host

Write-Host "== 2. Per day - failed vs got in" -ForegroundColor Cyan
$rows | Group-Object Day | Sort-Object Name | ForEach-Object { $g = $_.Group
    $bad = @($g | Where-Object Result -in 'blocked', 'wrong password', 'other').Count
    [pscustomobject]@{ Day = $_.Name; Attempts = $g.Count; Failed = $bad; 'Got in / pwd right' = $g.Count - $bad
        'Not GB' = @($g | Where-Object { $_.Country -and $_.Country -notin $AllowedCountries }).Count; Bar = ('#' * [Math]::Min(60, [Math]::Ceiling($bad / [Math]::Max(1, ($rows.Count / 400))))) } } |
    Format-Table -AutoSize | Out-String -Width $W | Write-Host

Write-Host "== 3. Most-targeted accounts (failed attempts)" -ForegroundColor Cyan
$rows | Where-Object Result -in 'blocked', 'wrong password', 'other' | Group-Object User | Sort-Object Count -Descending | Select-Object -First 20 | ForEach-Object {
    [pscustomobject]@{ Account = $_.Name; Failed = $_.Count; 'Known user' = $(if ($_.Name -in $known) { 'yes' } else { '' })
        Countries = (($_.Group.Country | Where-Object { $_ } | Sort-Object -Unique) -join ','); Tools = (($_.Group.Tool | Sort-Object -Unique) -join '; ') } } |
    Format-Table -AutoSize | Out-String -Width $W | Write-Host

Write-Host "== 4. Where failed attempts come from" -ForegroundColor Cyan
$fail = $rows | Where-Object Result -in 'blocked', 'wrong password', 'other'
$fail | Group-Object Country | Sort-Object Count -Descending | Select-Object -First 15 |
    ForEach-Object { [pscustomobject]@{ Country = $(if ($_.Name) { $_.Name } else { '?' }); Failed = $_.Count; Accounts = @($_.Group.User | Sort-Object -Unique).Count; IPs = @($_.Group.IP | Sort-Object -Unique).Count } } |
    Format-Table -AutoSize | Out-String -Width $W | Write-Host
Write-Host "   Top source IPs:" -ForegroundColor Cyan
$fail | Group-Object IP | Sort-Object Count -Descending | Select-Object -First 15 |
    ForEach-Object { [pscustomobject]@{ IP = $_.Name; Country = $_.Group[0].Country; Failed = $_.Count; Accounts = @($_.Group.User | Sort-Object -Unique).Count } } |
    Format-Table -AutoSize | Out-String -Width $W | Write-Host

$hits = @($rows | Where-Object Flag)
if ($hits) {
    Write-Host "== 5. RED - got in (or password accepted) by someone not in -KnownUsers, or from outside $($AllowedCountries -join ',')" -ForegroundColor Red
    $hits | Sort-Object TimeUTC | Format-Table TimeUTC, User, Tool, Result, Country, City, IP, CA, Risk, Flag -AutoSize | Out-String -Width 260 | Write-Host
    Write-Host "Check each with the person. If they didn't do it: reset password, Revoke-MgUserSignInSession -UserId <upn>, check MFA methods." -ForegroundColor Red
} else {
    Write-Host "== 5. Nobody outside -KnownUsers got in or had a password accepted, and nothing from outside $($AllowedCountries -join ','). Good." -ForegroundColor Green
}
Write-Host "`nAll rows: $csv"

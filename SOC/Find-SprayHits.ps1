<#
.SYNOPSIS
  READ-ONLY: did the 18 Dec 2026 password spray guess anyone's password?
.DESCRIPTION
  Reads Entra ID interactive sign-in logs (Microsoft Graph) for the targeted accounts and sorts every sign-in into:
    PASSWORD RIGHT  - success, or stopped AFTER the password was accepted (MFA prompt, MFA failed, Conditional Access,
                      security defaults, 'stay signed in?').  From an attacker this means the password is known.
    blocked         - locked out / malicious IP (50053)
    wrong password  - 50126
    other           - anything else
  A PASSWORD RIGHT row is flagged ATTACK if it came from the attack IP ranges, or from a country not in -AllowedCountries.
  Changes nothing. Signs in as you (pop-up). Needs a role that can read sign-in logs (Reports Reader, Security Reader or
  Global Reader). If a consent prompt appears for "Microsoft Graph Command Line Tools", that's your decision to accept.

  First time only:
    Install-Module Microsoft.Graph.Authentication, Microsoft.Graph.Reports -Scope CurrentUser
.EXAMPLE
  .\Find-SprayHits.ps1
  .\Find-SprayHits.ps1 -Hours 48 -Users c.davies@cabi.org,s.varia@cabi.org
#>
[CmdletBinding()]
param(
    [string[]]$Users = @('g.richards@cabi.org', 's.varia@cabi.org', 's.reed@cabi.org', 'c.davies@cabi.org', 'd.djeddour@cabi.org',
                         'j.crozier@cabi.org', 's.danielsen@cabi.org', 'h.jansen@cabi.org', 'c.parker@cabi.org', 'info@scidev.net',
                         'h.stewart@cabi.org', 'c.ashby@cabi.org', 't.davis@cabi.org', 'm.cock@cabi.org', 'q.zhang@cabi.org',
                         'shahid.hussain@cabi.org', 'n.aslam@cabi.org', 'h.hinz@cabi.org', 'r.shaw@cabi.org'),
    [int]$Hours = 24,
    # CABI office countries - a PASSWORD RIGHT sign-in from anywhere else is flagged. Edit to suit (travellers).
    [string[]]$AllowedCountries = @('GB', 'KE', 'CH', 'IN', 'PK', 'GH', 'UG', 'ZM', 'MY', 'CN'),
    # address prefixes seen in the spray
    [string[]]$AttackPrefixes = @('2602:fad4:', '2a0a:7e0', '2a0c:fa4', '2a0d:4b4', '109.173.39.103', '87.103.126.54', '14.102.50.25',
                                  '132.226.226.189', '172.59.196.171', '191.97.85.90', '50.49.104.77', '65.27.7.95'),
    [string]$OutDir = $(if (Test-Path 'C:\Scripts\SOC') { 'C:\Scripts\SOC\output' } else { Join-Path $PSScriptRoot 'output' })
)
$ErrorActionPreference = 'Stop'
Import-Module Microsoft.Graph.Reports -ErrorAction Stop
if (-not (Get-MgContext)) { Connect-MgGraph -Scopes 'AuditLog.Read.All', 'Directory.Read.All' -NoWelcome }

# error codes that only happen once the password has been accepted
$PasswordRight = @{
    0 = 'Success'; 50074 = 'MFA required'; 50076 = 'MFA required'; 50079 = 'MFA registration required'; 50072 = 'MFA registration required'
    500121 = 'MFA failed'; 50158 = 'External security challenge'; 53003 = 'Blocked by Conditional Access'; 530032 = 'Blocked by security defaults'
    50140 = 'Stay signed in prompt'; 50097 = 'Device authentication required'; 50125 = 'Password reset prompt'; 50055 = 'Password expired'
}
$since = (Get-Date).ToUniversalTime().AddHours(-$Hours).ToString('yyyy-MM-ddTHH:mm:ssZ')
$rows = foreach ($u in $Users) {
    Write-Host "Reading $u ..." -ForegroundColor DarkGray
    try {
        Get-MgAuditLogSignIn -All -Filter "userPrincipalName eq '$u' and createdDateTime ge $since" -ErrorAction Stop | ForEach-Object {
            $code = [int]$_.Status.ErrorCode; $ip = "$($_.IpAddress)"; $cc = "$($_.Location.CountryOrRegion)"
            $kind = if ($PasswordRight.ContainsKey($code)) { 'PASSWORD RIGHT' } elseif ($code -eq 50053) { 'blocked' } elseif ($code -eq 50126) { 'wrong password' } else { 'other' }
            $attackIp = [bool]($AttackPrefixes | Where-Object { $ip.StartsWith($_, [StringComparison]::OrdinalIgnoreCase) })
            [pscustomobject]@{
                TimeUTC  = $_.CreatedDateTime.ToString('dd MMM HH:mm')
                Account  = $u
                Result   = $kind
                Detail   = $(if ($PasswordRight.ContainsKey($code)) { $PasswordRight[$code] } else { "$code $($_.Status.FailureReason)" })
                Flag     = $(if ($kind -eq 'PASSWORD RIGHT' -and ($attackIp -or ($cc -and $cc -notin $AllowedCountries))) { 'ATTACK?' } else { '' })
                Country  = $cc
                City     = "$($_.Location.City)"
                IP       = $ip
                App      = "$($_.AppDisplayName)"
                Client   = "$($_.ClientAppUsed)"
                Risk     = "$($_.RiskLevelDuringSignIn)"
                CA       = "$($_.ConditionalAccessStatus)"
            }
        }
    } catch { Write-Warning "$u : $($_.Exception.Message)" }
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$csv = Join-Path $OutDir ("spray-signins-{0:yyyyMMdd-HHmm}.csv" -f (Get-Date))
$rows | Export-Csv $csv -NoTypeInformation

Write-Host "`n== Summary per account (last $Hours hours, interactive sign-ins)" -ForegroundColor Cyan
$rows | Group-Object Account | ForEach-Object {
    $g = $_.Group
    [pscustomobject]@{
        Account          = $_.Name
        'Password right' = @($g | Where-Object Result -eq 'PASSWORD RIGHT').Count
        'ATTACK?'        = @($g | Where-Object Flag).Count
        Blocked          = @($g | Where-Object Result -eq 'blocked').Count
        'Wrong pwd'      = @($g | Where-Object Result -eq 'wrong password').Count
        Countries        = (($g.Country | Where-Object { $_ } | Sort-Object -Unique) -join ',')
    }
} | Sort-Object 'ATTACK?', Blocked -Descending | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
$none = $Users | Where-Object { $_ -notin $rows.Account }
if ($none) { Write-Host "No sign-ins found for: $($none -join ', ')" -ForegroundColor DarkGray }

$hits = @($rows | Where-Object Flag)
if ($hits) {
    Write-Host "`n== ATTACK? - password accepted from an attack IP or a country outside -AllowedCountries" -ForegroundColor Red
    $hits | Sort-Object TimeUTC | Format-Table TimeUTC, Account, Detail, Country, City, IP, App, Risk, CA -AutoSize | Out-String -Width 250 | Write-Host
    Write-Host "For each account above: reset the password, revoke sessions (Revoke-MgUserSignInSession -UserId <upn>),`nand check its MFA methods for anything new. If it's a genuine traveller, ignore it." -ForegroundColor Red
} else {
    Write-Host "`nNo password accepted from the attack IPs or from outside $($AllowedCountries -join ',') - the spray did not guess a password." -ForegroundColor Green
}
Write-Host "`nAll rows saved to $csv"

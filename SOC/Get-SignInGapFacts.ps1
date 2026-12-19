<#
.SYNOPSIS
  READ-ONLY: how big are the sign-in gaps the collector doesn't see yet? Sizes them before we build the monitoring.
.DESCRIPTION
  1. Device code sign-ins (last -Days)               - who, from where, which app, got in or not
  2. Legacy authentication (last -Days)              - IMAP, POP, SMTP AUTH, ActiveSync, EWS...: successes vs failures per client
  3. Non-interactive sign-ins that SUCCEEDED from outside -HomeCountries (last -NonInteractiveHours) - token theft shows here
  4. Service principal (app) sign-ins (last 7 days)  - failures per app, and apps signing in from new IPs
  5. Directory audit (last -Days)                    - MFA methods added/removed, app consents, permission grants,
                                                        Conditional Access policy changes
  Changes nothing. Signs in as you. Needs Reports Reader / Security Reader / Global Reader.
  First time only:
    Install-Module Microsoft.Graph.Authentication, Microsoft.Graph.Reports, Microsoft.Graph.Beta.Reports -Scope CurrentUser
.EXAMPLE
  .\Get-SignInGapFacts.ps1
  .\Get-SignInGapFacts.ps1 -Days 7 -NonInteractiveHours 24
#>
[CmdletBinding()]
param(
    [int]$Days = 30,
    [int]$NonInteractiveHours = 6,          # non-interactive sign-ins are very numerous - keep this short at first
    [string[]]$HomeCountries = @('GB', 'KE', 'CH', 'IN', 'PK', 'GH', 'UG', 'ZM', 'MY', 'CN'),
    [string]$OutDir = $(if (Test-Path 'C:\Scripts\SOC') { 'C:\Scripts\SOC\output' } else { Join-Path $PSScriptRoot 'output' })
)
$ErrorActionPreference = 'Stop'
Import-Module Microsoft.Graph.Reports, Microsoft.Graph.Beta.Reports -ErrorAction Stop
if (-not (Get-MgContext)) { Connect-MgGraph -Scopes 'AuditLog.Read.All', 'Directory.Read.All' -NoWelcome }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$stamp = '{0:yyyyMMdd-HHmm}' -f (Get-Date); $W = 230
$since = (Get-Date).ToUniversalTime().AddDays(-$Days).ToString('yyyy-MM-ddTHH:mm:ssZ')
function Res($s) { $c = [int]$s.Status.ErrorCode; if ($c -eq 0) { 'SUCCESS' } elseif ($c -in 50074, 50076, 50079, 50072, 500121, 50158, 53003, 530032) { 'PASSWORD RIGHT' } else { 'failed' } }
function Row($s) { [pscustomobject]@{ TimeUTC = $s.CreatedDateTime.ToString('yyyy-MM-dd HH:mm'); User = "$($s.UserPrincipalName)".ToLower(); App = "$($s.AppDisplayName)"
    Client = "$($s.ClientAppUsed)"; Result = (Res $s); Code = [int]$s.Status.ErrorCode; Country = "$($s.Location.CountryOrRegion)"; City = "$($s.Location.City)"; IP = "$($s.IpAddress)"; Risk = "$($s.RiskLevelDuringSignIn)" } }
function Show($title, $rows, $props) { Write-Host "`n== $title" -ForegroundColor Cyan; if (-not $rows) { Write-Host "   none" -ForegroundColor Green; return }
    $rows | Format-Table $props -AutoSize | Out-String -Width $W | Write-Host }

# ---- 1. Device code
Write-Host "Reading device code sign-ins (last $Days days)..." -ForegroundColor DarkGray
$dc = @(); try { $dc = @(Get-MgBetaAuditLogSignIn -All -Filter "authenticationProtocol eq 'deviceCode' and createdDateTime ge $since" | ForEach-Object { Row $_ }) }
catch { Write-Warning "device code: $($_.Exception.Message)" }
$dc | Export-Csv "$OutDir\gap-devicecode-$stamp.csv" -NoTypeInformation
Show "1. Device code sign-ins, last $Days days: $($dc.Count) ($(@($dc | Where-Object Result -ne 'failed').Count) got in or password right)" `
    ($dc | Group-Object User, App, Result, Country | Sort-Object Count -Descending | Select-Object -First 25 | ForEach-Object {
        $g = $_.Group[0]; [pscustomobject]@{ User = $g.User; App = $g.App; Result = $g.Result; Country = $g.Country; Count = $_.Count; Last = ($_.Group.TimeUTC | Sort-Object)[-1] } }) `
    User, App, Result, Country, Count, Last

# ---- 2. Legacy authentication
$legacy = 'Authenticated SMTP', 'IMAP4', 'POP3', 'Exchange ActiveSync', 'Exchange Web Services', 'MAPI Over HTTP', 'Offline Address Book', 'Other clients', 'AutoDiscover', 'Exchange Online PowerShell', 'Reporting Web Services', 'Universal Outlook'
$la = [System.Collections.Generic.List[object]]::new()
foreach ($c in $legacy) {
    Write-Host "Reading legacy client '$c'..." -ForegroundColor DarkGray
    try { Get-MgAuditLogSignIn -All -Filter "clientAppUsed eq '$c' and createdDateTime ge $since" | ForEach-Object { $la.Add((Row $_)) } } catch { Write-Warning "$c : $($_.Exception.Message)" }
}
$la | Export-Csv "$OutDir\gap-legacyauth-$stamp.csv" -NoTypeInformation
Show "2. Legacy authentication, last $Days days: $($la.Count) attempts" ($la | Group-Object Client | Sort-Object Count -Descending | ForEach-Object { $g = $_.Group
    [pscustomobject]@{ Client = $_.Name; Attempts = $g.Count; Success = @($g | Where-Object Result -eq 'SUCCESS').Count; Failed = @($g | Where-Object Result -eq 'failed').Count
        Accounts = @($g.User | Sort-Object -Unique).Count; 'Not home' = @($g | Where-Object { $_.Country -and $_.Country -notin $HomeCountries }).Count } }) Client, Attempts, Success, Failed, Accounts, 'Not home'
Show "   Legacy auth SUCCESSES - these accounts break when legacy auth is blocked (CA001)" ($la | Where-Object Result -eq 'SUCCESS' | Group-Object User, Client | Sort-Object Count -Descending | Select-Object -First 25 |
    ForEach-Object { $g = $_.Group[0]; [pscustomobject]@{ User = $g.User; Client = $g.Client; Count = $_.Count; Countries = (($_.Group.Country | Sort-Object -Unique) -join ','); Last = ($_.Group.TimeUTC | Sort-Object)[-1] } }) User, Client, Count, Countries, Last

# ---- 3. Non-interactive successes from outside home countries
$ni = [System.Collections.Generic.List[object]]::new()
$sinceNi = (Get-Date).ToUniversalTime().AddHours(-$NonInteractiveHours).ToString('yyyy-MM-ddTHH:mm:ssZ')
Write-Host "Reading non-interactive sign-ins (last $NonInteractiveHours hours - this can take a few minutes)..." -ForegroundColor DarkGray
$total = 0
try { Get-MgBetaAuditLogSignIn -All -PageSize 999 -Filter "signInEventTypes/any(t: t eq 'nonInteractiveUser') and status/errorCode eq 0 and createdDateTime ge $sinceNi" |
        ForEach-Object { $total++; if ($_.Location.CountryOrRegion -and $_.Location.CountryOrRegion -notin $HomeCountries) { $ni.Add((Row $_)) } } }
catch { Write-Warning "non-interactive: $($_.Exception.Message)" }
$ni | Export-Csv "$OutDir\gap-noninteractive-$stamp.csv" -NoTypeInformation
Show "3. Non-interactive SUCCESSES outside $($HomeCountries -join ','), last $NonInteractiveHours h: $($ni.Count) of $total" ($ni | Group-Object User, Country | Sort-Object Count -Descending | Select-Object -First 25 |
    ForEach-Object { $g = $_.Group[0]; [pscustomobject]@{ User = $g.User; Country = $g.Country; City = $g.City; Count = $_.Count; IPs = @($_.Group.IP | Sort-Object -Unique).Count; Apps = (($_.Group.App | Sort-Object -Unique | Select-Object -First 3) -join '; ') } }) User, Country, City, Count, IPs, Apps

# ---- 4. Service principals
$since7 = (Get-Date).ToUniversalTime().AddDays(-7).ToString('yyyy-MM-ddTHH:mm:ssZ')
Write-Host "Reading service principal sign-ins (last 7 days)..." -ForegroundColor DarkGray
$sp = @(); try { $sp = @(Get-MgBetaAuditLogSignIn -All -PageSize 999 -Filter "signInEventTypes/any(t: t eq 'servicePrincipal') and createdDateTime ge $since7" |
        ForEach-Object { [pscustomobject]@{ App = "$($_.ServicePrincipalName)$($_.AppDisplayName)"; Ok = ([int]$_.Status.ErrorCode -eq 0); Code = [int]$_.Status.ErrorCode; Reason = "$($_.Status.FailureReason)"; IP = "$($_.IpAddress)"; Country = "$($_.Location.CountryOrRegion)" } }) }
catch { Write-Warning "service principals: $($_.Exception.Message)" }
$sp | Export-Csv "$OutDir\gap-serviceprincipals-$stamp.csv" -NoTypeInformation
Show "4. App (service principal) sign-ins, last 7 days: $($sp.Count)" ($sp | Group-Object App | Sort-Object Count -Descending | Select-Object -First 25 | ForEach-Object { $g = $_.Group
    [pscustomobject]@{ App = $_.Name; SignIns = $g.Count; Failed = @($g | Where-Object { -not $_.Ok }).Count; IPs = @($g.IP | Sort-Object -Unique).Count; Countries = (($g.Country | Where-Object { $_ } | Sort-Object -Unique) -join ',')
        'Top failure' = (($g | Where-Object { -not $_.Ok } | Group-Object Reason | Sort-Object Count -Descending | Select-Object -First 1).Name) } }) App, SignIns, Failed, IPs, Countries, 'Top failure'

# ---- 5. Directory audit
$acts = 'User registered security info', 'User registered all required security info', 'Admin registered security info', 'User deleted security info', 'Admin deleted security info',
        'User changed default security info', 'Consent to application', 'Add delegated permission grant', 'Add app role assignment to service principal',
        'Add conditional access policy', 'Update conditional access policy', 'Delete conditional access policy', 'Add service principal credentials', 'Update application - Certificates and secrets management '
$au = [System.Collections.Generic.List[object]]::new()
foreach ($a in $acts) {
    Write-Host "Reading audit '$a'..." -ForegroundColor DarkGray
    try { Get-MgAuditLogDirectoryAudit -All -Filter "activityDisplayName eq '$a' and activityDateTime ge $since" | ForEach-Object {
            $au.Add([pscustomobject]@{ TimeUTC = $_.ActivityDateTime.ToString('yyyy-MM-dd HH:mm'); Activity = $a.Trim(); Result = "$($_.Result)"
                By = "$($_.InitiatedBy.User.UserPrincipalName)$($_.InitiatedBy.App.DisplayName)"; IP = "$($_.InitiatedBy.User.IpAddress)"
                Target = (($_.TargetResources | ForEach-Object { "$($_.UserPrincipalName)$($_.DisplayName)" }) -join '; ') }) } }
    catch { Write-Warning "$a : $($_.Exception.Message)" }
}
$au | Export-Csv "$OutDir\gap-audit-$stamp.csv" -NoTypeInformation
Show "5. Directory audit, last $Days days: $($au.Count) events" ($au | Group-Object Activity | Sort-Object Count -Descending | ForEach-Object { [pscustomobject]@{ Activity = $_.Name; Count = $_.Count; Last = ($_.Group.TimeUTC | Sort-Object)[-1] } }) Activity, Count, Last
Show "   MFA method changes for the accounts targeted this month (check each is expected)" ($au | Where-Object { $_.Activity -match 'security info' -and $_.Target -match 'k\.panhwer|m\.parr|d\.djeddour|s\.varia|r\.shaw|c\.ashby|n\.aslam|r\.reeder|q\.zhang|c\.davies|c\.mcnamara|l\.copsey|h\.jansen|admin@' } |
    Sort-Object TimeUTC) TimeUTC, Activity, Target, By, IP
Show "   App consents and permission grants (illicit-consent check)" ($au | Where-Object Activity -match 'Consent|permission grant|app role' | Sort-Object TimeUTC -Descending | Select-Object -First 20) TimeUTC, Activity, By, Target
Show "   Conditional Access policy changes" ($au | Where-Object Activity -match 'conditional access' | Sort-Object TimeUTC -Descending) TimeUTC, Activity, By, Target
Write-Host "`nCSV files: $OutDir\gap-*-$stamp.csv"

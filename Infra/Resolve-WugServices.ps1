<#
.SYNOPSIS
  Turns WhatsUp Gold's service monitors (wug_services column of infra-devices.csv, e.g. "Rapid Recovery Service",
  "PROPHIX Process Scheduler") into real Windows service names, read from each server over WinRM.
.DESCRIPTION
  Run on the admin PC as a domain admin (WinRM to the servers), from C:\scripts\Infra.
    1. Check:  .\Resolve-WugServices.ps1
               -> wug-services-resolved.csv (one line per WUG monitor: the service(s) it matched, state, start mode, or NOT FOUND)
    2. Apply:  .\Resolve-WugServices.ps1 -Update
               -> fills the "services" column of infra-devices.csv
               -> writes extra-services.txt and sets $ExtraServices in both agent installers, so windows_exporter reports these services:
                  C:\scripts\windows_exporter\Deploy-WindowsExporter.ps1   (WinRM deploy)
                  C:\scripts\WindowsExporter\Install-WindowsExporter.ps1   (PDQ package)
  Then re-deploy the agent (so it picks up the new service list) and reload the probes - see the end of the output.
  Rows that are the same machine as another row (e.g. "UK-BS2.cabi.org - Prophix") give their services to that row.
  Read-only on the servers: it only lists services.
#>
[CmdletBinding()]
param(
    [string]$CsvPath = (Join-Path $PSScriptRoot 'infra-devices.csv'),
    [switch]$Update,
    [string[]]$Installers = @('C:\scripts\windows_exporter\Deploy-WindowsExporter.ps1', 'C:\scripts\WindowsExporter\Install-WindowsExporter.ps1')
)
$ErrorActionPreference = 'Stop'

# ---- read the CSV (comment lines kept for writing back)
$lines = Get-Content $CsvPath -Encoding UTF8
$comments = @($lines | Where-Object { $_ -like '#*' })
$rows = @($lines | Where-Object { $_ -and $_ -notlike '#*' } | ConvertFrom-Csv)

function Get-ShortName($r) {
    $n = if ($r.host -match '\.' -and $r.host -notmatch ' ') { $r.host } else { $r.name }
    (($n -split '\s+[-(]')[0] -split '\.')[0].Trim()
}

# rows that are the same machine as another (notes "same machine as X") hand their services to X
$byName = @{}; foreach ($r in $rows) { $byName[$r.name] = $r }
function Get-Owner($r) {
    if ($r.notes -match 'same machine as ([^;]+)') { $o = $byName[$Matches[1].Trim()]; if ($o) { return $o } }
    $r
}

# ---- WUG monitor text -> how to find the service (first rule that matches the monitor wins; then generic tries)
$Rules = @(
    @{ When = 'Rapid Recovery';                         Field = 'DisplayName'; Match = 'Rapid Recovery|AppAssure' }
    @{ When = 'SQLSERVERAGENT|SQL Server Agent';        Field = 'Name';        Match = '^(SQLSERVERAGENT|SQLAgent\$.+)$' }
    @{ When = 'SQL';                                    Field = 'Name';        Match = '^(MSSQLSERVER|MSSQL\$.+)$' }
    @{ When = 'DHCP';                                   Field = 'Name';        Match = '^DHCPServer$' }
    @{ When = 'Azure AD Sync$';                         Field = 'Name';        Match = '^ADSync$' }
    @{ When = 'Exchange Information Store';             Field = 'Name';        Match = '^MSExchangeIS$' }
    @{ When = 'HyperV Management|Virtual Machine Management'; Field = 'Name';  Match = '^vmms$' }
    @{ When = 'Host Compute';                           Field = 'Name';        Match = '^vmcompute$' }
    @{ When = 'Remote Desktop Connection Broker';       Field = 'Name';        Match = '^Tssdis$' }
    @{ When = 'RemoteApp and Desktop Connection Management'; Field = 'Name';   Match = '^TScPubRPC$' }
    @{ When = 'data gateway';                           Field = 'DisplayName'; Match = 'data gateway' }
    @{ When = 'WazuhSvc';                               Field = 'Name';        Match = '^WazuhSvc$' }
    @{ When = 'osqueryd';                               Field = 'Name';        Match = '^osqueryd$' }
    @{ When = '^Veeam Enterprise Manager Services$';    Field = 'DisplayName'; Match = 'Veeam Backup Enterprise Manager' }
    @{ When = 'CHPHR AD Connect|CIPHR';                 Field = 'DisplayName'; Match = 'Ciphr|AD Connect' }
    @{ When = 'Complete FTP';                           Field = 'DisplayName'; Match = 'Complete ?FTP' }
    @{ When = 'Buru SFTP Server Web Admin';             Field = 'DisplayName'; Match = 'Buru.*(Web|Admin)' }
    @{ When = 'Net2';                                   Field = 'DisplayName'; Match = 'Net2' }
    @{ When = 'Dream';                                  Field = 'DisplayName'; Match = 'Dream' }
)
function Find-Service($monitor, $svcs) {
    foreach ($rule in $Rules) {
        if ($monitor -match $rule.When) {
            $hit = @($svcs | Where-Object { $_.($rule.Field) -match $rule.Match })
            if ($hit) { return @{ Svc = $hit; How = "rule: $($rule.Field) ~ $($rule.Match)" } }
        }
    }
    $tries = [System.Collections.Generic.List[object]]::new()
    if ($monitor -match '\(([^)]+)\)\s*$') { $tries.Add(@('Name', $Matches[1].Trim())) }                 # "LogPoint AgentX (WazuhSvc)"
    if ($monitor -match '-([^-]+)$')       { $tries.Add(@('DisplayName', $Matches[1].Trim())) }         # "Veeam Backup Services-Veeam Mount Service"
    $tries.Add(@('DisplayName', $monitor.Trim()))
    $plain = ($monitor -replace '\(.*?\)', '' -replace '(?i)\b(service|monitor\d*)\b', '' -replace '\s+', ' ').Trim()
    foreach ($t in $tries) {
        $hit = @($svcs | Where-Object { $_.($t[0]) -eq $t[1] })
        if ($hit) { return @{ Svc = $hit; How = "exact $($t[0])" } }
    }
    if ($plain.Length -ge 4) {
        $hit = @($svcs | Where-Object { $_.DisplayName -like "*$plain*" -or $_.Name -like "*$plain*" })
        if ($hit -and $hit.Count -le 3) { return @{ Svc = $hit; How = "contains '$plain'" } }
    }
    $null
}

# ---- query each server once
$work = @($rows | Where-Object { $_.wug_services })
$report = [System.Collections.Generic.List[object]]::new()
$newServices = @{}     # owner row name -> set of service names
$cache = @{}
foreach ($r in $work) {
    $owner = Get-Owner $r
    $server = Get-ShortName $owner
    $monitors = @($r.wug_services -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($owner.agent -ne 'windows') {
        foreach ($m in $monitors) { $report.Add([pscustomobject]@{ Device = $owner.name; Server = $server; WugMonitor = $m; Service = ''; DisplayName = ''; State = ''; StartMode = ''; How = "SKIPPED: agent=$($owner.agent) (no windows_exporter)" }) }
        continue
    }
    if (-not $cache.ContainsKey($server)) {
        Write-Host "Reading services on $server ..." -NoNewline
        try {
            $cache[$server] = @(Get-CimInstance -ClassName Win32_Service -ComputerName $server -OperationTimeoutSec 60 |
                                Select-Object Name, DisplayName, State, StartMode)
            Write-Host " $($cache[$server].Count)"
        } catch { $cache[$server] = $null; Write-Host " FAILED: $($_.Exception.Message)" -ForegroundColor Red }
    }
    $svcs = $cache[$server]
    foreach ($m in $monitors) {
        if ($null -eq $svcs) { $report.Add([pscustomobject]@{ Device = $owner.name; Server = $server; WugMonitor = $m; Service = ''; DisplayName = ''; State = ''; StartMode = ''; How = 'SERVER NOT REACHABLE (WinRM)' }); continue }
        $f = Find-Service $m $svcs
        if (-not $f) { $report.Add([pscustomobject]@{ Device = $owner.name; Server = $server; WugMonitor = $m; Service = ''; DisplayName = ''; State = ''; StartMode = ''; How = 'NOT FOUND - add a rule or fill services by hand' }); continue }
        foreach ($s in $f.Svc) {
            $report.Add([pscustomobject]@{ Device = $owner.name; Server = $server; WugMonitor = $m; Service = $s.Name; DisplayName = $s.DisplayName; State = $s.State; StartMode = $s.StartMode; How = $f.How })
            if (-not $newServices.ContainsKey($owner.name)) { $newServices[$owner.name] = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase) }
            [void]$newServices[$owner.name].Add($s.Name)
        }
    }
}
$out = Join-Path $PSScriptRoot 'wug-services-resolved.csv'
$report | Export-Csv $out -NoTypeInformation -Encoding UTF8
$report | Sort-Object Device, WugMonitor | Format-Table Device, WugMonitor, Service, State, StartMode, How -AutoSize
$found = @($report | Where-Object Service).Count; $miss = @($report | Where-Object { -not $_.Service }).Count
Write-Host "$found monitors matched to a service, $miss not (see How). Full list: $out" -ForegroundColor Cyan

if (-not $Update) { Write-Host "Nothing changed. Check the list, then run again with -Update." -ForegroundColor Yellow; return }

# ---- 1) services column of infra-devices.csv (existing hand-entered names are kept)
foreach ($r in $rows) {
    if ($newServices.ContainsKey($r.name)) {
        $set = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($x in @($r.services -split ';' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) { [void]$set.Add($x) }
        foreach ($x in $newServices[$r.name]) { [void]$set.Add($x) }
        $r.services = ($set -join ';')
    }
}
Copy-Item $CsvPath "$CsvPath.bak" -Force
$csv = @($comments) + @($rows | ConvertTo-Csv -NoTypeInformation)
[System.IO.File]::WriteAllLines($CsvPath, $csv, [System.Text.UTF8Encoding]::new($false))
Write-Host "Updated $CsvPath ($($newServices.Count) servers; backup .bak)" -ForegroundColor Green

# ---- servers that should run windows_exporter (agent=windows) - the list for Deploy-WindowsExporter.ps1
@($rows | Where-Object { $_.agent -eq 'windows' } | ForEach-Object { (Get-ShortName $_).ToUpper() } | Sort-Object -Unique) |
    Set-Content (Join-Path $PSScriptRoot 'agents-windows.txt') -Encoding ASCII

# ---- 2) the service list windows_exporter reports (all servers share one list; services a server doesn't have are ignored)
$all = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($r in $rows) { foreach ($x in @($r.services -split ';' | Where-Object { $_ })) { [void]$all.Add($x.Trim()) } }
$all | Set-Content (Join-Path $PSScriptRoot 'extra-services.txt') -Encoding ASCII
# windows_exporter uses Go regular expressions and the list goes into an MSI property with no spaces allowed:
# escape the name, then let "." stand for each space (".NET" writes "\ ", which Go rejects)
$regex = (@($all) | ForEach-Object { ([regex]::Escape($_)) -replace '\\ ', '.' }) -join '|'
if ($regex -match '[\s"]') { throw "A service name still contains a space or quote after escaping - check extra-services.txt" }
foreach ($f in $Installers) {
    if (-not (Test-Path $f)) { Write-Host "  not found, skipped: $f" -ForegroundColor Yellow; continue }
    $t = Get-Content $f -Raw
    if ($t -notmatch '(?m)^\$ExtraServices = ') { Write-Host "  $f has no `$ExtraServices line - use the updated installer from C:\scripts\Infra" -ForegroundColor Yellow; continue }
    Copy-Item $f "$f.bak" -Force
    $newLine = "`$ExtraServices = '$regex'   # written by Resolve-WugServices.ps1 $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
    $t = [regex]::Replace($t, '(?m)^\$ExtraServices = .*$', { param($m) $newLine })
    [System.IO.File]::WriteAllText($f, $t, [System.Text.UTF8Encoding]::new($false))
    Write-Host "  $f : `$ExtraServices = $($all.Count) services" -ForegroundColor Green
}
Write-Host @"

Next:
 1. Re-deploy the agent so it reports these services (it re-applies settings on servers that already have it):
      cd C:\scripts\windows_exporter
      .\Deploy-WindowsExporter.ps1 -ComputerName (Get-Content C:\scripts\Infra\agents-windows.txt)
    (or push the PDQ package with the updated Install-WindowsExporter.ps1)
 2. Copy infra-devices.csv to the master and reload the probes:
      scp C:\scripts\Infra\infra-devices.csv its@kubernetes-master-01:~/infra/
      ssh its@kubernetes-master-01 "cd ~/infra && sed -i 's/\r$//' infra-devices.csv && ./install-infra.sh --targets"
"@

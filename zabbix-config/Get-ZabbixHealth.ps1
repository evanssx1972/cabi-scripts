<#
.SYNOPSIS
    Shows what Zabbix is complaining about right now, grouped so firewall gaps stand out.

.DESCRIPTION
    Read-only. Pulls:
      * every trigger currently in a problem state (with host, site, severity)
      * every agent / SNMP interface Zabbix can't reach, with Zabbix's own error text
    and works out the likely fix for each (TCP 10050, UDP 161, ICMP, or "install the agent").
    Writes three CSVs next to the script and prints a summary by site.

.EXAMPLE
    .\Get-ZabbixHealth.ps1
    .\Get-ZabbixHealth.ps1 -Site KE          # one site only
#>
[CmdletBinding()]
param(
    [string]$ApiToken,
    [string]$ZabbixUrl = 'http://10.10.5.54/api_jsonrpc.php',
    [string]$ZabbixServerIp = '10.10.5.54',
    [string]$Site,
    [string]$OutDir = $PSScriptRoot
)
$ErrorActionPreference = 'Stop'
if (-not $ApiToken -or $ApiToken -match '[<>]' -or $ApiToken.Trim().Length -lt 32) {
    $sec = Read-Host 'Zabbix API token (input hidden)' -AsSecureString
    $ApiToken = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
}
$ApiToken = $ApiToken.Trim()

function Invoke-ZbxApi {
    param([string]$Method, $Params)
    $body = @{ jsonrpc = '2.0'; method = $Method; params = $Params; id = 1 } | ConvertTo-Json -Depth 10
    $r = Invoke-RestMethod -Uri $ZabbixUrl -Method Post -ContentType 'application/json-rpc' `
            -Headers @{ Authorization = "Bearer $ApiToken" } -Body $body
    if ($r.error) {
        if ($r.error.data -match 'Session terminated|Not authori') { throw 'Zabbix rejected the API token (wrong, expired or revoked).' }
        throw "Zabbix API $Method failed: $($r.error.message) $($r.error.data)"
    }
    $r.result
}

$sev = @{ '0' = 'Not classified'; '1' = 'Information'; '2' = 'Warning'; '3' = 'Average'; '4' = 'High'; '5' = 'Disaster' }
$ifType = @{ '1' = 'Agent'; '2' = 'SNMP'; '3' = 'IPMI'; '4' = 'JMX' }
$stamp = Get-Date -Format yyyyMMdd-HHmm

# ---------------------------------------------------------------- data
$hosts = Invoke-ZbxApi 'host.get' @{
    output = @('hostid', 'host', 'name', 'status'); monitored_hosts = $true
    selectInterfaces = @('type', 'ip', 'dns', 'useip', 'port', 'main', 'available', 'error')
    selectTags = @('tag', 'value'); selectHostGroups = @('name')
}
$byId = @{}
foreach ($h in $hosts) {
    $tag = { param($k) ($h.tags | Where-Object tag -eq $k | Select-Object -First 1).value }
    $type = ($h.hostgroups.name | Where-Object { $_ -like 'CABI/*' } | Select-Object -First 1) -replace '^CABI/', ''
    $mainIp = ($h.interfaces | Where-Object main -eq '1' | Select-Object -First 1).ip
    $byId[$h.hostid] = [pscustomobject]@{ Host = $h.name; Site = (& $tag 'site'); Env = (& $tag 'env'); Role = (& $tag 'role'); Type = $type; IP = $mainIp; Raw = $h }
}

$triggers = Invoke-ZbxApi 'trigger.get' @{
    output = @('triggerid', 'description', 'priority', 'lastchange')
    filter = @{ value = 1 }; monitored = $true; skipDependent = $true; expandDescription = $true
    selectHosts = @('hostid')
}

# ---------------------------------------------------------------- problems
$problems = foreach ($t in $triggers) {
    foreach ($th in $t.hosts) {
        $hi = $byId[$th.hostid]; if (-not $hi) { continue }
        $d = $t.description
        $cause = switch -Regex ($d) {
            'Unavailable by ICMP ping'                  { 'ICMP blocked or host down'; break }
            'agent is not available|agent.*unreachable' { 'Agent unreachable (TCP 10050)'; break }
            'No SNMP data|SNMP.*not available'          { 'SNMP unreachable (UDP 161)'; break }
            'High ICMP ping response|ping loss'          { 'Slow / lossy link'; break }
            'space is (critically )?low|Disk|FS \['       { 'Disk space'; break }
            'service .* is not running|Service'         { 'Windows service stopped'; break }
            'CPU|memory|Memory|swap'                    { 'CPU / memory'; break }
            'restarted|uptime'                          { 'Recently restarted'; break }
            default                                     { 'Other' }
        }
        [pscustomobject]@{
            Severity = $sev["$($t.priority)"]; SevNo = [int]$t.priority; Site = $hi.Site; Host = $hi.Host; IP = $hi.IP
            Type = $hi.Type; Env = $hi.Env; Cause = $cause; Problem = $d
            Since = [DateTimeOffset]::FromUnixTimeSeconds([int64]$t.lastchange).LocalDateTime
        }
    }
}
$problems = @($problems | Where-Object { -not $Site -or $_.Site -eq $Site } | Sort-Object @{e = 'SevNo'; Descending = $true }, Site, Host)

# ---------------------------------------------------------------- unreachable interfaces
$ifIssues = foreach ($hi in $byId.Values) {
    if ($Site -and $hi.Site -ne $Site) { continue }
    foreach ($i in $hi.Raw.interfaces) {
        if ($i.available -ne '2') { continue }
        $t = $ifType[[string]$i.type]
        $err = [string]$i.error
        $fix = if (-not $i.ip -or $i.ip -eq '0.0.0.0') { 'Host has no valid IP (0.0.0.0): fix the interface or delete the host' } else { switch ($t) {
            'Agent' {
                if ($err -match 'refused') { 'Port reachable but closed: install/start Zabbix Agent 2' }
                elseif ($err -match 'timed out|timeout|No route|unreachable') { "Firewall: allow TCP $($i.port) from $ZabbixServerIp, or agent not installed" }
                elseif ($err -match 'reset|not allowed|rejected') { "Agent running but rejects $ZabbixServerIp : check Server= in zabbix_agent2.conf" }
                else { "Check agent + TCP $($i.port) from $ZabbixServerIp" }
            }
            'SNMP' {
                if ($err -match '(?i)timeout|timed out|no response') { "Firewall UDP $($i.port) from $ZabbixServerIp, device SNMP ACL, or wrong community" }
                elseif ($err -match '(?i)authori|community|unknown user|usm') { 'SNMP credentials wrong: community/v3 user on host vs device' }
                elseif ($err -match '(?i)no such|oid|cannot parse') { 'Device answers SNMP but not the template OIDs: use a vendor template' }
                else { 'Check SNMP settings / community on the device' }
            }
            default { 'Check interface settings' }
        } }
        [pscustomobject]@{ Site = $hi.Site; Host = $hi.Host; Type = $hi.Type; Interface = $t; IP = $i.ip; Port = $i.port; Error = $err; LikelyFix = $fix }
    }
}
$ifIssues = @($ifIssues | Sort-Object Site, Interface, Host)

# ---------------------------------------------------------------- output
$pCsv = Join-Path $OutDir "zabbix-problems-$stamp.csv"
$iCsv = Join-Path $OutDir "zabbix-unreachable-$stamp.csv"
$fCsv = Join-Path $OutDir "zabbix-firewall-asks-$stamp.csv"
$problems | Select-Object Severity, Site, Host, IP, Type, Env, Cause, Problem, Since | Export-Csv $pCsv -NoTypeInformation
$ifIssues | Export-Csv $iCsv -NoTypeInformation

# Firewall asks: one row per site + protocol, with the destination IPs
$fw = @()
foreach ($g in ($ifIssues | Where-Object { $_.LikelyFix -like 'Firewall*' } | Group-Object Site, Interface, Port)) {
    $f = $g.Group[0]
    $fw += [pscustomobject]@{ Site = $f.Site; Protocol = $(if ($f.Interface -eq 'SNMP') { "UDP $($f.Port)" } else { "TCP $($f.Port)" })
        Source = $ZabbixServerIp; Count = $g.Count; Destinations = ($g.Group.IP | Sort-Object -Unique) -join ', ' }
}
foreach ($g in ($problems | Where-Object { $_.Cause -eq 'ICMP blocked or host down' -and $_.IP -and $_.IP -ne '0.0.0.0' } | Group-Object Site)) {
    $fw += [pscustomobject]@{ Site = $g.Group[0].Site; Protocol = 'ICMP echo'; Source = $ZabbixServerIp; Count = $g.Count
        Destinations = ($g.Group.IP | Sort-Object -Unique) -join ', ' }
}
$fw = @($fw | Sort-Object Site, Protocol)
$fw | Export-Csv $fCsv -NoTypeInformation

Write-Host "`n=== Problems right now: $($problems.Count) ===" -ForegroundColor Cyan
$problems | Group-Object Severity | Sort-Object { ($_.Group[0]).SevNo } -Descending |
    ForEach-Object { Write-Host ("  {0,-15} {1}" -f $_.Name, $_.Count) }

Write-Host "`n=== By cause and site ===" -ForegroundColor Cyan
$sites = @($problems.Site + $ifIssues.Site | Where-Object { $_ } | Sort-Object -Unique)
$causes = @($problems.Cause | Sort-Object -Unique)
$matrix = foreach ($c in $causes) {
    $row = [ordered]@{ Cause = $c }
    foreach ($s in $sites) { $n = @($problems | Where-Object { $_.Cause -eq $c -and $_.Site -eq $s }).Count; $row[$s] = $(if ($n) { $n } else { '' }) }
    $row.Total = @($problems | Where-Object Cause -eq $c).Count
    [pscustomobject]$row
}
$matrix | Sort-Object Total -Descending | Format-Table -AutoSize | Out-String -Width 250 | Write-Host

Write-Host "=== Interfaces Zabbix can't reach: $($ifIssues.Count) ===" -ForegroundColor Cyan
$ifIssues | Group-Object LikelyFix | Sort-Object Count -Descending |
    ForEach-Object { Write-Host ("  {0,4}  {1}" -f $_.Count, $_.Name) }

Write-Host "`n=== Zabbix's error text (most common first) ===" -ForegroundColor Cyan
$ifIssues | Group-Object Interface, { ($_.Error -replace '\d+\.\d+\.\d+\.\d+(:\d+)?', '<ip>' -replace '\s+', ' ').Trim() } |
    Sort-Object Count -Descending | Select-Object -First 10 |
    ForEach-Object { Write-Host ("  {0,4}  {1}" -f $_.Count, $_.Name) }

if ($fw) {
    Write-Host "`n=== Suggested firewall openings (source $ZabbixServerIp) ===" -ForegroundColor Cyan
    $fw | Format-Table Site, Protocol, Count, Destinations -AutoSize -Wrap | Out-String -Width 250 | Write-Host
}

Write-Host "CSV files:" -ForegroundColor Cyan
Write-Host "  $pCsv`n  $iCsv`n  $fCsv"
Write-Host "Before acting on a 'Firewall' row, check the host is actually up and (for Agent) that the agent is installed." -ForegroundColor DarkGray

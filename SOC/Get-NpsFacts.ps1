<#
.SYNOPSIS
  READ-ONLY: where do VPN (RADIUS) sign-ins get checked, and what do the NPS logs show? Fact-find before adding VPN failed logins to Grafana.
.DESCRIPTION
  1. Finds NPS servers: members of the AD group "RAS and IAS Servers", plus any server with the NPS service (IAS) running
     (checked on -ComputerName if given).
  2. On each NPS server: IAS service, windows_exporter service and its collectors, RADIUS clients (which FortiGates/APs
     ask it), network policies, and whether NPS auditing is on.
  3. Security log events 6272 (granted) and 6273 (denied) for the last -Days: counts per day, denials by reason,
     top denied accounts and calling stations (client IPs), per RADIUS client.
  Changes nothing. Run as a domain admin (reads the Security log remotely over WinRM).
.EXAMPLE
  .\Get-NpsFacts.ps1
  .\Get-NpsFacts.ps1 -ComputerName HQ-NPS01 -Days 3
#>
[CmdletBinding()]
param([string[]]$ComputerName, [int]$Days = 7)
$ErrorActionPreference = 'Stop'
if (-not $ComputerName) {
    try {
        Import-Module ActiveDirectory -ErrorAction Stop
        $ComputerName = @(Get-ADGroupMember 'RAS and IAS Servers' | Where-Object objectClass -eq 'computer' | ForEach-Object { $_.Name })
        Write-Host "AD group 'RAS and IAS Servers': $($ComputerName -join ', ')" -ForegroundColor Cyan
    } catch { throw "Could not read the 'RAS and IAS Servers' group ($($_.Exception.Message)). Re-run with -ComputerName <NPS server>." }
    if (-not $ComputerName) { throw "No computers in 'RAS and IAS Servers'. Re-run with -ComputerName <NPS server>." }
}
foreach ($c in $ComputerName) {
    Write-Host "`n================ $c" -ForegroundColor Cyan
    try {
        Invoke-Command -ComputerName $c -ArgumentList $Days -ErrorAction Stop -ScriptBlock {
            param($Days)
            $since = (Get-Date).AddDays(-$Days)
            "== Services"
            Get-Service IAS, windows_exporter -ErrorAction SilentlyContinue | Format-Table Name, Status, StartType -AutoSize | Out-String
            $we = Get-CimInstance Win32_Service -Filter "Name='windows_exporter'" -ErrorAction SilentlyContinue
            if ($we) { "windows_exporter command line: $($we.PathName)" } else { "windows_exporter not installed" }
            "`n== NPS auditing (Network Policy Server subcategory)"
            auditpol /get /subcategory:"Network Policy Server" 2>&1 | Select-String 'Network Policy Server' | ForEach-Object { "  $_" }
            if (Get-Command Get-NpsRadiusClient -ErrorAction SilentlyContinue) {
                "`n== RADIUS clients"
                Get-NpsRadiusClient | Format-Table Name, Address, Enabled, VendorName -AutoSize | Out-String
            }
            "`n== Network policies"
            netsh nps show np 2>$null | Select-String 'Name|State|Processing order' | ForEach-Object { "  $($_.Line.Trim())" }
            "`n== Security log 6272 (granted) / 6273 (denied), last $Days days"
            $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 6272, 6273; StartTime = $since } -ErrorAction SilentlyContinue)
            if (-not $ev) { "  none - NPS auditing may be off, or nothing authenticated here"; return }
            $rows = foreach ($e in $ev) {
                $x = [xml]$e.ToXml(); $d = @{}; foreach ($n in $x.Event.EventData.Data) { $d[$n.Name] = $n.'#text' }
                [pscustomobject]@{ Day = $e.TimeCreated.ToString('yyyy-MM-dd'); Result = $(if ($e.Id -eq 6272) { 'granted' } else { 'DENIED' })
                    User = "$($d.SubjectUserName)$(if ($d.FullyQualifiedSubjectUserName -and $d.FullyQualifiedSubjectUserName -ne '-') { '' })"; Account = $d.FullyQualifiedSubjectUserName
                    Station = $d.CallingStationID; Client = $d.ClientName; ClientIP = $d.ClientIPAddress; Policy = $d.NetworkPolicyName; Reason = $d.Reason; Code = $d.ReasonCode }
            }
            $rows | Group-Object Day | Sort-Object Name | ForEach-Object { [pscustomobject]@{ Day = $_.Name; Granted = @($_.Group | Where-Object Result -eq 'granted').Count; Denied = @($_.Group | Where-Object Result -eq 'DENIED').Count } } | Format-Table -AutoSize | Out-String
            $den = $rows | Where-Object Result -eq 'DENIED'
            "== Denied by reason"
            $den | Group-Object Code, Reason | Sort-Object Count -Descending | Select-Object -First 10 | Format-Table Count, Name -AutoSize | Out-String -Width 200
            "== Denied by RADIUS client (which FortiGate / AP / VPN asked)"
            $rows | Group-Object Client, ClientIP | Sort-Object Count -Descending | ForEach-Object { [pscustomobject]@{ Client = $_.Name; All = $_.Count; Denied = @($_.Group | Where-Object Result -eq 'DENIED').Count } } | Format-Table -AutoSize | Out-String -Width 200
            "== Top denied accounts"
            $den | Group-Object Account | Sort-Object Count -Descending | Select-Object -First 15 | ForEach-Object { [pscustomobject]@{ Account = $_.Name; Denied = $_.Count; Stations = @($_.Group.Station | Sort-Object -Unique).Count; Reasons = (($_.Group.Code | Sort-Object -Unique) -join ',') } } | Format-Table -AutoSize | Out-String -Width 200
            "== Top denied calling stations (client public IP or MAC)"
            $den | Group-Object Station | Sort-Object Count -Descending | Select-Object -First 10 | ForEach-Object { [pscustomobject]@{ Station = $_.Name; Denied = $_.Count; Accounts = @($_.Group.Account | Sort-Object -Unique).Count } } | Format-Table -AutoSize | Out-String -Width 200
        }
    } catch { Write-Warning "$c : $($_.Exception.Message)" }
}

<#
.SYNOPSIS
  Adds Exchange monitoring to the Exchange servers (default HQ-EX001, HQ-EX1). Run from an admin PC as a domain admin
  (WinRM to the servers), in PowerShell:   cd C:\scripts\Exchange;  .\Install-ExchangeMonitoring.ps1
.DESCRIPTION
  Per server:
   1. windows_exporter (already installed by Deploy-WindowsExporter.ps1): turns on its built-in 'exchange' collector
      (RPC/MAPI latency and users, OWA / ActiveSync / Autodiscover, transport queues, AD (LDAP) latency) and adds the
      Exchange services to the "critical service stopped" list. Edits the service's command line, then restarts it.
   2. Copies cabi-exchange-textfile.ps1 and schedules it every 15 minutes as SYSTEM ("CABI Exchange textfile"):
      databases, DAG copies, queues, mail flow, certificates, health sets, maintenance mode, version.
   3. Checks both work and prints what it found.
  Changes nothing in Exchange itself - the script only runs Get-* cmdlets. Re-running is safe.
  -WhatIf shows what would change.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string[]]$ComputerName = @('HQ-EX001', 'HQ-EX1'),
    [string]$TextfileScript = (Join-Path $PSScriptRoot 'cabi-exchange-textfile.ps1'),
    [int]$Port = 9182
)
$ErrorActionPreference = 'Stop'
if (-not (Test-Path $TextfileScript)) { throw "Missing $TextfileScript" }
# Exchange services that must be running (POP3/IMAP left out - often disabled on purpose)
$exServices = 'MSExchangeADTopology|MSExchangeAntispamUpdate|MSExchangeDagMgmt|MSExchangeDelivery|MSExchangeDiagnostics|MSExchangeEdgeSync|' +
              'MSExchangeFastSearch|MSExchangeFrontEndTransport|MSExchangeHM|MSExchangeHMRecovery|MSExchangeIS|MSExchangeMailboxAssistants|' +
              'MSExchangeMailboxReplication|MSExchangeRepl|MSExchangeRPC|MSExchangeServiceHost|MSExchangeSubmission|MSExchangeThrottling|' +
              'MSExchangeTransport|MSExchangeTransportLogSearch|HostControllerService'

$results = foreach ($c in $ComputerName) {
    $r = [pscustomobject]@{ Server = $c; Exporter = ''; Exchange = ''; Textfile = '' }
    Write-Host "`n== $c" -ForegroundColor Cyan
    try {
        if (-not (Test-WSMan -ComputerName $c -ErrorAction SilentlyContinue)) { throw 'WinRM not reachable' }
        $sess = New-PSSession -ComputerName $c
        try {
            # ---- 1. windows_exporter: exchange collector + Exchange services
            $exp = Invoke-Command -Session $sess -ArgumentList $exServices, ([bool]$WhatIfPreference) {
                param($exServices, $whatIf)
                $ErrorActionPreference = 'Stop'
                $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\windows_exporter'
                if (-not (Test-Path $key)) { return 'NOT INSTALLED - run Deploy-WindowsExporter.ps1 -ComputerName ' + $env:COMPUTERNAME + ' first' }
                $old = (Get-ItemProperty $key).ImagePath; $new = $old; $notes = @(); $cfg = $null
                # collectors: --collectors.enabled cpu,...  (with or without quotes / =)
                if ($new -match '--collectors\.enabled[ =]"?([^" ]+)"?') {
                    if ($Matches[1] -notmatch '(^|,)exchange(,|$)') { $new = $new.Replace($Matches[1], $Matches[1] + ',exchange'); $notes += 'exchange collector on' }
                    else { $notes += 'exchange collector already on' }
                } elseif ($new -match '--config\.file[ =]"?([^"]+)"?') {
                    $cfg = $Matches[1]; $y = "$(Get-Content $cfg -Raw -ErrorAction SilentlyContinue)"
                    if ($y.Trim() -eq '') {
                        # empty config = exporter on defaults: write the CABI standard settings + exchange collector
                        $svc = "(?i)^($exServices|Netlogon|W32Time|WinRM|EventLog|Dnscache|LanmanServer|LanmanWorkstation|MpsSvc|W3SVC|WAS|IISADMIN|VeeamTransportSvc|ds_agent|TMBMServer|Heimdal.*|FA_Scheduler|FCT.*)$"
                        $yaml = @"
# Written by Install-ExchangeMonitoring.ps1 $(Get-Date -Format 'yyyy-MM-dd HH:mm') - CABI standard collectors + Exchange
collectors:
  enabled: cpu,logical_disk,memory,net,os,physical_disk,service,system,textfile,update,exchange
collector:
  service:
    include: '$svc'
  textfile:
    directories: 'C:\Program Files\windows_exporter\textfile_inputs'
  update:
    scrape-interval: 6h
log:
  level: warn
"@
                        if (-not $whatIf) {
                            if (Test-Path $cfg) { Copy-Item $cfg "$cfg.bak" -Force }
                            [System.IO.File]::WriteAllText($cfg, $yaml, [System.Text.UTF8Encoding]::new($false))
                            New-Item -ItemType Directory -Force -Path 'C:\Program Files\windows_exporter\textfile_inputs' | Out-Null
                            if (-not (Get-NetFirewallRule -DisplayName 'windows_exporter*' -ErrorAction SilentlyContinue)) {
                                New-NetFirewallRule -DisplayName 'windows_exporter (Prometheus)' -Direction Inbound -Protocol TCP -LocalPort 9182 -RemoteAddress 10.10.4.0/24 -Action Allow | Out-Null
                            }
                        }
                        $notes += "config was empty - wrote CABI standard config with exchange collector (in $cfg)"
                    } elseif ($y -match '(?m)^(\s*enabled:\s*"?)([^"\r\n]+)') {
                        if ($Matches[2] -notmatch 'exchange') {
                            if (-not $whatIf) { Copy-Item $cfg "$cfg.bak" -Force; Set-Content $cfg ($y.Replace($Matches[0], $Matches[0] + ',exchange')) -Encoding ascii }
                            $notes += "exchange collector on (in $cfg)"
                        } else { $notes += 'exchange collector already on' }
                    } else { return "CHECK BY HAND: no 'enabled:' line in $cfg" }
                } else { return "CHECK BY HAND - service command line: $old" }
                # Exchange services into the critical-service list
                if ($new -notmatch 'MSExchangeIS' -and $new -notmatch '--config\.file') {
                    if ($new -match '--collector\.service\.include=\(\?i\)\^\(') { $new = $new.Replace('--collector.service.include=(?i)^(', "--collector.service.include=(?i)^($exServices|"); $notes += 'Exchange services watched' }
                    else { $new = "$new --collector.service.include=(?i)^($exServices)$"; $notes += 'Exchange services watched (new list)' }
                }
                if ($new -ne $old -and -not $whatIf) { Set-ItemProperty $key -Name ImagePath -Value $new }
                if (-not $whatIf -and ($new -ne $old -or $notes -match 'in ')) {
                    try { Restart-Service windows_exporter -Force } catch { }
                    Start-Sleep -Seconds 15
                    $okNow = try { (Invoke-WebRequest -UseBasicParsing 'http://localhost:9182/metrics' -TimeoutSec 30).StatusCode -eq 200 } catch { $false }
                    if (-not $okNow) {          # exporter did not come back: put the old settings back
                        if ($cfg -and (Test-Path "$cfg.bak")) { Copy-Item "$cfg.bak" $cfg -Force }
                        if ($new -ne $old) { Set-ItemProperty $key -Name ImagePath -Value $old }
                        try { Restart-Service windows_exporter -Force } catch { }
                        return "ROLLED BACK - windows_exporter did not start with the new settings (old settings restored). Check the Application event log for windows_exporter."
                    }
                }
                ($notes -join '; ') + $(if ($whatIf) { ' (WhatIf - nothing changed)' })
            }
            $r.Exporter = $exp; Write-Host "  exporter : $exp"
            if ($exp -like 'NOT INSTALLED*' -or $exp -like 'CHECK BY HAND*' -or $exp -like 'ROLLED BACK*') { $r; continue }

            # ---- 2. Exchange textfile script + scheduled task
            if ($PSCmdlet.ShouldProcess($c, 'install CABI Exchange textfile task')) {
                Invoke-Command -Session $sess { New-Item -ItemType Directory -Force -Path 'C:\ProgramData\CABI\windows_exporter' | Out-Null }
                Copy-Item -ToSession $sess -Path $TextfileScript -Destination 'C:\ProgramData\CABI\windows_exporter\cabi-exchange-textfile.ps1' -Force
                Invoke-Command -Session $sess {
                    $script = 'C:\ProgramData\CABI\windows_exporter\cabi-exchange-textfile.ps1'
                    $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`""
                    $trg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 15)
                    $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 12) -StartWhenAvailable -MultipleInstances IgnoreNew
                    Register-ScheduledTask -TaskName 'CABI Exchange textfile' -Action $act -Trigger $trg -Settings $set -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
                    Remove-Item 'C:\Program Files\windows_exporter\textfile_inputs\cabi_exchange.prom' -ErrorAction SilentlyContinue
                    Start-ScheduledTask -TaskName 'CABI Exchange textfile'
                }
                Write-Host '  textfile : task installed, first run started (Exchange cmdlets take 1-3 minutes)...'

                # ---- 3. check
                $chk = Invoke-Command -Session $sess -ArgumentList $Port {
                    param($port)
                    $f = 'C:\Program Files\windows_exporter\textfile_inputs\cabi_exchange.prom'
                    for ($i = 0; $i -lt 24 -and -not (Test-Path $f); $i++) { Start-Sleep -Seconds 10 }
                    $m = try { (Invoke-WebRequest -UseBasicParsing "http://localhost:$port/metrics" -TimeoutSec 60).Content } catch { '' }
                    $exch = @(($m -split "`n") | Where-Object { $_ -match '^windows_exchange_' }).Count
                    if (-not (Test-Path $f)) { return @{ ex = $exch; tf = 'NOT WRITTEN after 4 min - run the script by hand with -Print to see why' } }
                    $t = Get-Content $f
                    $bad = @($t | Where-Object { $_ -match 'cabi_exchange_section_ok\{section="([^"]+)".*\} 0$' } | ForEach-Object { ($_ -replace '.*section="([^"]+)".*', '$1') })
                    $dbs = @($t | Where-Object { $_ -match '^cabi_exchange_db_mounted' }).Count
                    $ver = ($t | Where-Object { $_ -match '^cabi_exchange_version_info' }) -replace '.*build="([^"]+)".*product="([^"]+)".*', 'Exchange $2 build $1'
                    @{ ex = $exch; tf = "OK - $(@($t).Count) lines, $dbs database(s) mounted here, $ver" + $(if ($bad) { "; sections FAILED: $($bad -join ', ')" }) }
                }
                $r.Exchange = "$($chk.ex) windows_exchange_* series"; $r.Textfile = $chk.tf
                Write-Host "  exchange : $($r.Exchange)$(if ($chk.ex -eq 0) { '  <- collector not running: check the exporter command line' })"
                Write-Host "  textfile : $($chk.tf)"
            }
        } finally { Remove-PSSession $sess }
    } catch { $r.Exporter = "FAILED: $($_.Exception.Message)"; Write-Host "  FAILED: $($_.Exception.Message)" -ForegroundColor Red }
    $r
}
$results | Format-Table -AutoSize -Wrap
Write-Host @"
Next, on kubernetes-master-01 - check Prometheus is scraping both servers (each should say 1):
  curl -s -H "Authorization: Bearer `$GRAFANA_TOKEN" 'https://internal-grafana.cabi.org/api/datasources/proxy/uid/PBFA97CFB590B2093/api/v1/query' --data-urlencode 'query=up{job="windows",instance=~"hq-ex001|hq-ex1"}'
If a server is missing, add it with:  .\Deploy-WindowsExporter.ps1 -ComputerName <server>  and apply the new windows-targets.yaml.
"@

<#
.SYNOPSIS
  Installs/updates windows_exporter + the CABI textfile task on Windows Servers (2016-2025), and writes the list of
  servers to add to Prometheus (windows-targets-add.txt) for the Kubernetes monitoring stack.
.DESCRIPTION
  Run from an admin PC as a domain admin (needs WinRM to the servers and the ActiveDirectory module).
    1. Download the windows_exporter MSI (amd64) from https://github.com/prometheus-community/windows_exporter/releases
       and save it next to this script (or pass -MsiPath).
    2. Check first:   .\Deploy-WindowsExporter.ps1 -WhatIf
       Pilot:         .\Deploy-WindowsExporter.ps1 -ComputerName HQ-APP01,HQ-APP02
       Target list:   .\Deploy-WindowsExporter.ps1 -CsvPath '.\Servers Global.csv'             (Heimdal export: Name, Online status, ...)
       Part of list:  .\Deploy-WindowsExporter.ps1 -CsvPath '.\Servers Global.csv' -NameLike 'HQ-*','UK-*'
       Everything:    .\Deploy-WindowsExporter.ps1                                               (AD: Server 2019/2025)
    3. It writes windows-targets-add.txt (the servers that installed OK). Copy it to kubernetes-master-01 and run
       ~/infra/merge-windows-targets.sh ~/windows-targets-add.txt  - it ADDS them to the live list (never replaces it).
  Re-running is safe. New server / older agent: installs or upgrades with the MSI. Same or newer agent already there
  (Windows Installer will not re-run the same version - error 1603): only the service list is changed - added to the
  server's own list, agent restarted, and put back as it was if the agent does not come back.
  The exporter only accepts connections from the Kubernetes nodes (firewall rule, default 10.10.4.0/24).
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string[]]$ComputerName,                                   # default: all enabled Server 2019/2025 computers in AD
    [string]$CsvPath,                                          # server list CSV with a Name column (e.g. Heimdal export)
    [string[]]$NameLike = @('*'),                              # only these names from the list (wildcards)
    [switch]$IncludeOffline,                                   # CSV: also try servers marked Online status = false
    [string]$MsiPath = (Get-ChildItem -Path $PSScriptRoot -Filter 'windows_exporter-*-amd64.msi' -ErrorAction SilentlyContinue |
                        Sort-Object Name -Descending | Select-Object -First 1).FullName,
    [string]$TextfileScript = (Join-Path $PSScriptRoot 'cabi-windows-textfile.ps1'),
    [string]$AllowFrom = '10.10.4.0/24',                       # Kubernetes nodes (Prometheus)
    [int]$Port = 9182,
    # services watched by the "critical service stopped" alert (only ones that exist on a server are reported)
    [string]$CriticalServices = 'Netlogon|W32Time|WinRM|EventLog|Dnscache|LanmanServer|LanmanWorkstation|MpsSvc|NTDS|DNS|DFSR|Kdc|IsmServ|' +
                                'MSSQLSERVER|MSSQL\$.*|SQLSERVERAGENT|SQLAgent\$.*|W3SVC|WAS|IISADMIN|Spooler|VeeamBackupSvc|VeeamTransportSvc|' +
                                'ds_agent|TMBMServer|Heimdal.*|FA_Scheduler|FCT.*',
    [int]$StaleDays = 30,                                      # skip AD computers that have not logged on for this long
    [string[]]$Exclude = @('HVCluster'),                       # cluster names / not real servers (wildcards allowed)
    [string]$AddFile = (Join-Path $PSScriptRoot 'windows-targets-add.txt')   # servers that installed OK, to merge into Prometheus
)
$ErrorActionPreference = 'Stop'

# deploy script version 2026-12-09c (in-place service list for existing agents; empty config.yaml handled; IIS collector on web servers)
# ---- extra services to watch (WhatsUp Gold service monitors), one shared list - written by C:\scripts\Infra\Resolve-WugServices.ps1 -Update
$ExtraServices = 'ADConnectorSvc|ADSync|Ciphr.AD.Connector|CompleteFTP|DHCPServer|DreamLicenceServer|MSExchangeIS|MSSQL\$FCEMS|MSSQL\$SQL2016|MSSQLSERVER|OpdgUpdaterService|osqueryd|PBIEgwService|Process.Scheduler.Service|ProcessService|PROPHIX.Workflow.Service|RapidRecoveryAgent|RapidRecoveryCore|RapidRecoveryMongod|RebexBuruSftp|RebexBuruSftpWA|SQLAgent\$SQL2016|SQLSERVERAGENT|TScPubRPC|Tssdis|VeeamCatalogSvc|VeeamEnterpriseManagerSvc|VeeamRESTSvc|vmcompute|vmms|WazuhSvc'   # written by Resolve-WugServices.ps1 2026-12-09 15:41
if ($ExtraServices) { $CriticalServices += '|' + $ExtraServices }

if (-not $MsiPath -or -not (Test-Path $MsiPath)) { throw "windows_exporter MSI not found - download windows_exporter-<version>-amd64.msi next to this script or pass -MsiPath." }
if (-not (Test-Path $TextfileScript)) { throw "Missing $TextfileScript" }

# ---- which servers
$skipped = [System.Collections.Generic.List[object]]::new()
if ($CsvPath) {
    $rows = @(Import-Csv $CsvPath | Where-Object { $_.Name })
    if (-not $IncludeOffline -and ($rows | Get-Member -Name 'Online status')) {
        $rows | Where-Object { $_.'Online status' -eq 'false' } | ForEach-Object { $skipped.Add([pscustomobject]@{ Server = $_.Name; Fqdn = ''; OS = ''; Result = 'SKIPPED: offline in list' }) }
        $rows = @($rows | Where-Object { $_.'Online status' -ne 'false' })
    }
    $ComputerName = @($rows.Name | Where-Object { $n = $_; $NameLike | Where-Object { $n -like $_ } })
}
$servers = if ($ComputerName) {
    foreach ($c in ($ComputerName | Sort-Object -Unique)) {
        if ($Exclude | Where-Object { $c -like $_ }) { continue }
        $a = Get-ADComputer -Filter "Name -eq '$c'" -Properties OperatingSystem, DNSHostName
        if ($a) { $a } else { $skipped.Add([pscustomobject]@{ Server = $c; Fqdn = ''; OS = ''; Result = 'SKIPPED: not in AD (workgroup server?)' }) }
    }
} else {
    $cut = (Get-Date).AddDays(-$StaleDays)
    Get-ADComputer -Filter { Enabled -eq $true -and (OperatingSystem -like '*Server 2019*' -or OperatingSystem -like '*Server 2025*') } `
        -Properties OperatingSystem, DNSHostName, LastLogonDate | Where-Object { $_.LastLogonDate -gt $cut } |
        Where-Object { $n = $_.Name; -not ($Exclude | Where-Object { $n -like $_ }) }
}
$servers = @($servers | Sort-Object Name)
Write-Host "Servers: $($servers.Count)  MSI: $(Split-Path $MsiPath -Leaf)" -ForegroundColor Cyan

# no spaces or quotes in here - it goes into the MSI EXTRA_FLAGS property
$flags = "--collector.service.include=(?i)^($CriticalServices)$ --collector.update.scrape-interval=6h"
if ($CriticalServices -match '[\s"]') { throw 'CriticalServices must not contain spaces or quotes' }
$collectors = 'cpu,logical_disk,memory,net,os,physical_disk,service,system,textfile,update'
$msiName = Split-Path $MsiPath -Leaf
$results = foreach ($s in $servers) {
    $name = $s.Name; $fqdn = if ($s.DNSHostName) { $s.DNSHostName } else { $name }
    $os = if ($s.OperatingSystem -match '(2012|2016|2019|2022|2025)') { $Matches[1] } else { 'other' }
    $r = [pscustomobject]@{ Server = $name; Fqdn = $fqdn; OS = $os; Result = '' }
    if (-not $PSCmdlet.ShouldProcess($fqdn, "install $msiName + textfile task")) { $r.Result = 'WhatIf'; $r; continue }
    try {
        if (-not (Test-WSMan -ComputerName $fqdn -ErrorAction SilentlyContinue)) { throw 'WinRM not reachable' }
        $sess = New-PSSession -ComputerName $fqdn
        try {
            Invoke-Command -Session $sess { New-Item -ItemType Directory -Force -Path 'C:\ProgramData\CABI\windows_exporter' | Out-Null }
            Copy-Item -ToSession $sess -Path $MsiPath -Destination "C:\ProgramData\CABI\windows_exporter\$msiName" -Force
            Copy-Item -ToSession $sess -Path $TextfileScript -Destination 'C:\ProgramData\CABI\windows_exporter\cabi-windows-textfile.ps1' -Force
            $out = Invoke-Command -Session $sess -ArgumentList $msiName, $collectors, $flags, $AllowFrom, $Port {
                param($msiName, $collectors, $flags, $allowFrom, $port)
                # web servers also get IIS metrics (for servers already on this version use Enable-IisMetrics.ps1)
                if ((Get-Service W3SVC -ErrorAction SilentlyContinue) -and $collectors -notmatch '(^|,)iis(,|$)') { $collectors += ',iis' }
                $have = (Get-Item 'C:\Program Files\windows_exporter\windows_exporter.exe' -ErrorAction SilentlyContinue).VersionInfo.ProductVersion
                # compare major.minor.patch only: Windows shows 0.32.2 as "0.32.2.1000"
                $hv = if ($have -match '^(\d+)\.(\d+)\.(\d+)') { [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" }
                $mv = if ($msiName -match '(\d+)\.(\d+)\.(\d+)') { [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" }
                $mode = ''
                if ($hv -and $mv -and $hv -ge $mv -and (Get-Service windows_exporter -ErrorAction SilentlyContinue)) {
                    # ---- already on this version (or newer): Windows Installer will not re-run itself (error 1603), so only change the
                    # service list the agent reports. Our services are ADDED to the server's own list (Exchange servers keep theirs).
                    $newInc = if ($flags -match '--collector\.service\.include=(\S+)') { $Matches[1] } else { '' }
                    function Merge-Include([string]$old, [string]$add) {
                        $parts = foreach ($x in @($old, $add)) { $y = $x.Trim("'", '"', ' '); if ($y -match '\^\((.*)\)\$$') { $y = $Matches[1] }; $y -split '\|' }
                        '(?i)^(' + ((@($parts) | Where-Object { $_ } | Select-Object -Unique) -join '|') + ')$'
                    }
                    $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\windows_exporter'
                    $img = (Get-ItemProperty $key).ImagePath
                    $cfg = if ($img -match '--config\.file[= ]"?([^"]+?\.ya?ml)"?(\s|$)') { $Matches[1] } else { $null }
                    $y = if ($cfg -and (Test-Path $cfg)) { "$(Get-Content $cfg -Raw)" } else { '' }     # newer MSIs leave an EMPTY config.yaml
                    $undo = $null
                    if ($img -match '--collector\.service\.include[= ]("?)([^" ]+)\1' -or -not ($y -match "(?m)^\s*include:\s*\S")) {
                        # the list is on the agent's command line (MSI installs), or nowhere yet: edit the command line
                        if ($img -match '--collector\.service\.include[= ]("?)([^" ]+)\1') {
                            $merged = Merge-Include $Matches[2] $newInc
                            $img2 = [regex]::Replace($img, '--collector\.service\.include[= ]("?)([^" ]+)\1', { param($m) '--collector.service.include=' + $merged }, 1)
                        } else { $img2 = "$img --collector.service.include=$newInc" }
                        $old = $img; $undo = { Set-ItemProperty $key -Name ImagePath -Value $old }
                        Set-ItemProperty $key -Name ImagePath -Value $img2
                        $mode = 'reconfigured (service command line)'
                    } else {
                        # the list is in the agent's config file (e.g. the Exchange servers): add ours to it
                        $null = $y -match "(?m)^(\s*)include:\s*(.+?)\s*$"
                        $merged = Merge-Include $Matches[2] $newInc
                        $y2 = [regex]::Replace($y, "(?m)^(\s*)include:\s*.+?\s*$", { param($m) $m.Groups[1].Value + "include: '" + $merged + "'" }, 1)
                        Copy-Item $cfg "$cfg.bak" -Force; $undo = { Copy-Item "$cfg.bak" $cfg -Force }
                        [System.IO.File]::WriteAllText($cfg, $y2, [System.Text.UTF8Encoding]::new($false))
                        $mode = "reconfigured ($cfg)"
                    }
                    Restart-Service windows_exporter -Force
                    Start-Sleep -Seconds 8
                    $ok = (Get-Service windows_exporter).Status -eq 'Running' -and
                          $(try { [bool](Invoke-WebRequest -UseBasicParsing "http://localhost:$port/metrics" -TimeoutSec 20).Content } catch { $false })
                    if (-not $ok) {
                        & $undo; Restart-Service windows_exporter -Force -ErrorAction SilentlyContinue
                        throw "agent did not start with the new service list - old setting put back ($mode)"
                    }
                } else {
                    # ---- new install or upgrade: the MSI
                    $msi = "C:\ProgramData\CABI\windows_exporter\$msiName"
                    $log = 'C:\ProgramData\CABI\windows_exporter\install.log'
                    $msiArgs = @('/i', "`"$msi`"", '/qn', '/norestart', '/l*v', "`"$log`"",
                                 "ENABLED_COLLECTORS=$collectors", "LISTEN_PORT=$port", 'ADDLOCAL=FirewallException', "REMOTE_ADDR=$allowFrom",
                                 'TEXTFILE_DIRS="C:\Program Files\windows_exporter\textfile_inputs"', "EXTRA_FLAGS=`"$flags`"")
                    $p = Start-Process msiexec.exe -ArgumentList $msiArgs -Wait -PassThru
                    if ($p.ExitCode -notin 0, 3010) { throw "msiexec exit $($p.ExitCode) - see $log" }
                    $mode = if ($have) { "upgraded $have -> $mv" } else { "installed $mv" }
                }
                # make sure the firewall rule only allows Prometheus
                Get-NetFirewallRule -DisplayName 'windows_exporter*' -ErrorAction SilentlyContinue | Set-NetFirewallRule -RemoteAddress $allowFrom
                # textfile task every 15 minutes as SYSTEM
                $script = 'C:\ProgramData\CABI\windows_exporter\cabi-windows-textfile.ps1'
                $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`""
                $trg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 15)
                $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -StartWhenAvailable -MultipleInstances IgnoreNew
                Register-ScheduledTask -TaskName 'CABI windows_exporter textfile' -Action $act -Trigger $trg -Settings $set `
                    -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
                Start-ScheduledTask -TaskName 'CABI windows_exporter textfile'
                Start-Sleep -Seconds 20
                $svc = Get-Service windows_exporter
                $m = try { (Invoke-WebRequest -UseBasicParsing "http://localhost:$port/metrics" -TimeoutSec 30).Content } catch { '' }
                "$mode; service=$($svc.Status) metrics=$([bool]$m) textfile=$($m -match 'cabi_textfile_up 1') update=$($m -match 'windows_update_scrape_timestamp_seconds')"
            }
            $r.Result = "OK $out"
        } finally { Remove-PSSession $sess }
    } catch {
        $at = $_.InvocationInfo; $where = if ($at -and $at.ScriptLineNumber) { " [line $($at.ScriptLineNumber): $($at.Line.Trim())]" } else { '' }
        $r.Result = "FAILED: $($_.Exception.Message)$where"
    }
    $r
    Write-Host ('{0,-20} {1}' -f $name, $r.Result)
}

$results = @($results) + @($skipped)
$results | Format-Table -AutoSize
$results | Export-Csv (Join-Path $PSScriptRoot ("windows-exporter-deploy-{0:yyyyMMdd-HHmm}.csv" -f (Get-Date))) -NoTypeInformation

# ---- servers to ADD to Prometheus (never a full list: the live list on the cluster is the master copy)
# On kubernetes-master-01:  ~/infra/merge-windows-targets.sh ~/windows-targets-add.txt   (adds only what is missing; backup first)
$ok = @($results | Where-Object Result -like 'OK*')
if ($ok -and $PSCmdlet.ShouldProcess($AddFile, 'write servers to add')) {
    $lines = @("# os fqdn:port - written by Deploy-WindowsExporter.ps1 $(Get-Date -Format 'yyyy-MM-dd HH:mm'). Merge with: ~/infra/merge-windows-targets.sh ~/windows-targets-add.txt")
    $lines += @($ok | Sort-Object Server | ForEach-Object { "$($_.OS) $($_.Fqdn.ToLower()):$Port" })
    [System.IO.File]::WriteAllLines($AddFile, $lines, [System.Text.UTF8Encoding]::new($false))
    Write-Host "Wrote $AddFile ($($ok.Count) servers). Then:" -ForegroundColor Green
    Write-Host "  scp `"$AddFile`" its@kubernetes-master-01:~/" -ForegroundColor Green
    Write-Host "  ssh its@kubernetes-master-01 `"~/infra/merge-windows-targets.sh ~/windows-targets-add.txt`"" -ForegroundColor Green
}

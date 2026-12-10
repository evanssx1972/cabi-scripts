$ErrorActionPreference = 'Stop'

# ---- settings (same as Deploy-WindowsExporter.ps1)
$AllowFrom  = '10.10.4.0/24'
$Port       = 9182
$Collectors = 'cpu,logical_disk,memory,net,os,physical_disk,service,system,textfile,update'
# web servers also get IIS metrics (requests, errors, connections, app pool state per site / app pool)
if (Get-Service W3SVC -ErrorAction SilentlyContinue) { $Collectors += ',iis' }
$CriticalServices = 'Netlogon|W32Time|WinRM|EventLog|Dnscache|LanmanServer|LanmanWorkstation|MpsSvc|NTDS|DNS|DFSR|Kdc|IsmServ|' +
                    'MSSQLSERVER|MSSQL\$.*|SQLSERVERAGENT|SQLAgent\$.*|W3SVC|WAS|IISADMIN|Spooler|VeeamBackupSvc|VeeamTransportSvc|' +
                    'ds_agent|TMBMServer|Heimdal.*|FA_Scheduler|FCT.*'
# ---- extra services to watch (WhatsUp Gold service monitors), one shared list - written by C:\scripts\Infra\Resolve-WugServices.ps1 -Update
$ExtraServices = 'ADConnectorSvc|ADSync|Ciphr.AD.Connector|CompleteFTP|DHCPServer|DreamLicenceServer|MSExchangeIS|MSSQL\$FCEMS|MSSQL\$SQL2016|MSSQLSERVER|OpdgUpdaterService|osqueryd|PBIEgwService|Process.Scheduler.Service|ProcessService|PROPHIX.Workflow.Service|RapidRecoveryAgent|RapidRecoveryCore|RapidRecoveryMongod|RebexBuruSftp|RebexBuruSftpWA|SQLAgent\$SQL2016|SQLSERVERAGENT|TScPubRPC|Tssdis|VeeamCatalogSvc|VeeamEnterpriseManagerSvc|VeeamRESTSvc|vmcompute|vmms|WazuhSvc'   # written by Resolve-WugServices.ps1 2026-12-09 15:41
if ($ExtraServices) { $CriticalServices += '|' + $ExtraServices }
$Flags = "--collector.service.include=(?i)^($CriticalServices)$ --collector.update.scrape-interval=6h"

# ---- locate the package files (PDQ drops them next to the script / in the working dir)
$src = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
Write-Output "Source dir: $src"
$msiFile = Get-ChildItem $src -Filter 'windows_exporter-*-amd64.msi' | Sort-Object Name -Descending | Select-Object -First 1
$txtFile = Join-Path $src 'cabi-windows-textfile.ps1'
if (-not $msiFile)              { Write-Error "MSI not found in $src"; exit 1 }
if (-not (Test-Path $txtFile))  { Write-Error "Textfile script not found in $src"; exit 1 }

# ---- stage files
$dir = 'C:\ProgramData\CABI\windows_exporter'
New-Item -ItemType Directory -Force -Path $dir | Out-Null
Copy-Item $msiFile.FullName "$dir\$($msiFile.Name)" -Force
Copy-Item $txtFile "$dir\cabi-windows-textfile.ps1" -Force
$msi = "$dir\$($msiFile.Name)"
$log = "$dir\install.log"

# ---- install / upgrade (skipped if same MSI + same settings already applied)
$stamp = (Get-FileHash $msi -Algorithm SHA256).Hash + '|' + $Collectors + '|' + $Port + '|' + $AllowFrom + '|' + $Flags
$stampHash = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($stamp)))
$marker = "$dir\applied.txt"
$svc = Get-Service windows_exporter -ErrorAction SilentlyContinue
$upToDate = $svc -and (Test-Path $marker) -and ((Get-Content $marker -Raw).Trim() -eq $stampHash)

if (-not $upToDate) {
    $msiArgs = @('/i', "`"$msi`"", '/qn', '/norestart', '/l*v', "`"$log`"",
                 "ENABLED_COLLECTORS=$Collectors", "LISTEN_PORT=$Port", 'ADDLOCAL=FirewallException', "REMOTE_ADDR=$AllowFrom",
                 'TEXTFILE_DIRS="C:\Program Files\windows_exporter\textfile_inputs"', "EXTRA_FLAGS=`"$Flags`"")
    $p = Start-Process msiexec.exe -ArgumentList $msiArgs -Wait -PassThru
    if ($p.ExitCode -notin 0, 3010) { Write-Error "msiexec exit $($p.ExitCode) - see $log"; exit $p.ExitCode }
    Set-Content $marker $stampHash
}

# ---- firewall: only the Prometheus nodes
Get-NetFirewallRule -DisplayName 'windows_exporter*' -ErrorAction SilentlyContinue | Set-NetFirewallRule -RemoteAddress $AllowFrom

# ---- textfile task every 15 min as SYSTEM
$script = "$dir\cabi-windows-textfile.ps1"
$act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`""
$trg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 15)
$set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -StartWhenAvailable -MultipleInstances IgnoreNew
Register-ScheduledTask -TaskName 'CABI windows_exporter textfile' -Action $act -Trigger $trg -Settings $set `
    -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
Start-ScheduledTask -TaskName 'CABI windows_exporter textfile'
Start-Sleep -Seconds 20

# ---- verify
$svc = Get-Service windows_exporter -ErrorAction SilentlyContinue
$m = try { (Invoke-WebRequest -UseBasicParsing "http://localhost:$Port/metrics" -TimeoutSec 30).Content } catch { '' }
$summary = "service=$($svc.Status) metrics=$([bool]$m) textfile=$($m -match 'cabi_textfile_up 1') update=$($m -match 'windows_update_scrape_timestamp_seconds') iis=$($m -match 'windows_iis_') msi=$($msiFile.Name)"
Write-Output $summary
if ($svc.Status -ne 'Running' -or -not $m) { exit 1 }
exit 0
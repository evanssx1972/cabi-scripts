<#
.SYNOPSIS
  Auto-restarts watched Windows services that have stopped, before WindowsCriticalServiceStopped emails anyone.
.DESCRIPTION
  Runs on HQ-AUTO1 every 5 minutes (scheduled task - see -Register). The alert waits 20 minutes, so a service this
  script restarts never pages anyone; if it can't (not allowed, failed, or tried too often) the alert fires as before.

  Each run:
    1. Asks Prometheus which watched services are stopped but set to start automatically (same test as the alert).
    2. Skips anything silenced in Alertmanager (planned work), excluded servers, and services not in -RestartServices.
    3. Starts the service over WinRM, waits, checks it is Running. At most -MaxAttempts tries per server+service per
       24 hours (default 3) - after that it gives up and leaves it to a person, so a crashing service can't loop.
    4. Logs every action (D:\ScriptOutput\service-remediation) and updates the NOC Automation tiles (Pushgateway job
       service_autofix). ServiceAutoRestartGaveUp alerts when it has given up on something.

  DRY RUN BY DEFAULT - nothing is changed unless you add -Apply.
    .\Invoke-ServiceRemediation.ps1                      # dry run: what would be restarted
    .\Invoke-ServiceRemediation.ps1 -Apply               # do it once
    .\Invoke-ServiceRemediation.ps1 -Register            # create the 5-minute scheduled task (runs with -Apply)

  Needs (environment variables, or -EnvFile with NAME=value lines - the same file as Invoke-ServerFixes.ps1):
    GRAFANA_URL, GRAFANA_TOKEN   (Viewer is enough)    and kubectl + a kubeconfig for the on-prem cluster
  The account it runs as needs local admin (WinRM) on the servers - same as Deploy-WindowsExporter.ps1.
#>
[CmdletBinding()]
param(
    [switch]$Apply,
    [switch]$Register,                                           # create/refresh the scheduled task, then stop
    # services this script may restart. Deliberately NOT here: DCs' NTDS/DNS/Kdc/Netlogon/DFSR, SQL, Exchange, DHCP,
    # Hyper-V, RDS broker - a stopped one of those needs a person to look at why first.
    [string]$RestartServices = '^(Heimdal.*|FCT.*|FA_Scheduler|osqueryd|WazuhSvc|lpagent|ds_agent|TMBMServer|RapidRecoveryAgent|' +
                               'Veeam(Backup|Broker|Mount|Web|Catalog|Transport|EnterpriseManager|REST)Svc|Spooler|W32Time|WinRM|' +
                               'Ciphr.AD.Connector|ADConnectorSvc|RebexBuruSftp(WA)?|CompleteFTP|DreamLicenceServer|PBIEgwService|' +
                               'Process.Scheduler.Service|ProcessService|PROPHIX.Workflow.Service)$',
    [string[]]$Exclude = @(),                                    # server names never touched (wildcards), e.g. 'HQ-EX*'
    [int]$MaxAttempts = 3,                                       # per server+service per 24 hours, then give up
    [int]$MaxPerRun = 10,                                        # restarts per run - limits the blast radius
    [string]$EnvFile,
    [string]$OutDir = $(if (Test-Path 'D:\ScriptOutput') { 'D:\ScriptOutput\service-remediation' } else { Join-Path $PSScriptRoot 'output' }),
    [string]$PrometheusUid = 'PBFA97CFB590B2093',
    [string]$KubeConfig = $env:KUBECONFIG,
    [switch]$SkipNoc
)
$ErrorActionPreference = 'Stop'

if ($Register) {
    $me = $MyInvocation.MyCommand.Path
    $args2 = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$me`" -Apply" + $(if ($EnvFile) { " -EnvFile `"$EnvFile`"" } else { '' })
    $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $args2 -WorkingDirectory (Split-Path $me)
    $trg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
    $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 4) -MultipleInstances IgnoreNew -StartWhenAvailable
    $cred = Get-Credential -Message 'Account the task runs as (needs WinRM admin on the servers, e.g. the deploy service account)'
    Register-ScheduledTask -TaskName 'CABI service auto-restart' -Action $act -Trigger $trg -Settings $set `
        -User $cred.UserName -Password $cred.GetNetworkCredential().Password -RunLevel Highest -Force | Out-Null
    Write-Host "Scheduled task 'CABI service auto-restart' runs every 5 minutes as $($cred.UserName) (with -Apply)." -ForegroundColor Green
    return
}

if ($EnvFile) {
    Get-Content $EnvFile | Where-Object { $_ -match '^\s*([A-Z_]+)\s*=\s*(.*)$' } | ForEach-Object {
        $k, $v = $_ -split '=', 2; [Environment]::SetEnvironmentVariable($k.Trim(), $v.Trim().Trim('"').Trim("'"))
    }
}
foreach ($v in 'GRAFANA_URL', 'GRAFANA_TOKEN') { if (-not [Environment]::GetEnvironmentVariable($v)) { throw "Set $v (environment variable or -EnvFile)" } }
if ($KubeConfig) { $env:KUBECONFIG = $KubeConfig }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$statePath = Join-Path $OutDir 'attempts.json'
$logPath = Join-Path $OutDir ("service-remediation-{0:yyyyMMdd}.csv" -f (Get-Date))
$now = Get-Date

# ---------------------------------------------------------------- 1. what is stopped (same test as the alert, watched services only)
# the watch list lives in the alert rule; this asks for stopped+automatic services and filters by -RestartServices below
$q = 'max by (instance, service) (label_replace(windows_service_state{job="windows",state="running"}, "service", "$1", "name", "(.+)")) == 0 ' +
     'and on (instance, service) max by (instance, service) (label_replace(windows_service_start_mode{job="windows",start_mode="auto"}, "service", "$1", "name", "(.+)")) == 1'
$u = "$($env:GRAFANA_URL.TrimEnd('/'))/api/datasources/proxy/uid/$PrometheusUid/api/v1/query?query=" + [uri]::EscapeDataString($q)
$r = Invoke-RestMethod -Uri $u -Headers @{ Authorization = "Bearer $env:GRAFANA_TOKEN" } -TimeoutSec 60
if ($r.status -ne 'success') { throw 'Prometheus query failed' }
$stopped = @($r.data.result | ForEach-Object { [pscustomobject]@{ Server = $_.metric.instance; Service = $_.metric.service } })

# ---------------------------------------------------------------- 2. silences (planned work) from Alertmanager
function Invoke-Alertmanager([string]$path) {
    $pf = Start-Process kubectl -ArgumentList 'port-forward', '-n', 'monitoring', 'svc/alertmanager-operated', '19093:9093' -PassThru -WindowStyle Hidden
    try { Start-Sleep -Seconds 3; Invoke-RestMethod -Uri "http://127.0.0.1:19093$path" -TimeoutSec 30 }
    finally { if ($pf -and -not $pf.HasExited) { Stop-Process -Id $pf.Id -Force } }
}
$silences = @()
try { $silences = @(Invoke-Alertmanager '/api/v2/silences' | Where-Object { $_.status.state -eq 'active' }) }
catch { Write-Warning "Could not read Alertmanager silences ($($_.Exception.Message)) - nothing will be restarted this run, to be safe"; $stopped = @() }
function Test-Silenced($server, $service) {
    $labels = @{ alertname = 'WindowsCriticalServiceStopped'; instance = $server; service = $service; severity = 'critical' }
    foreach ($s in $silences) {
        $all = $true
        foreach ($m in $s.matchers) {
            $val = if ($labels.ContainsKey($m.name)) { $labels[$m.name] } else { '' }
            $hit = if ($m.isRegex) { $val -match "^(?:$($m.value))$" } else { $val -eq $m.value }
            if ($m.PSObject.Properties['isEqual'] -and $m.isEqual -eq $false) { $hit = -not $hit }
            if (-not $hit) { $all = $false; break }
        }
        if ($all) { return $true }
    }
    $false
}

# ---------------------------------------------------------------- 3. attempts so far (last 24 hours)
$state = @{}
if (Test-Path $statePath) {
    try { (Get-Content $statePath -Raw | ConvertFrom-Json).PSObject.Properties | ForEach-Object { $state[$_.Name] = @($_.Value) } } catch { }
}
foreach ($k in @($state.Keys)) { $state[$k] = @($state[$k] | Where-Object { [datetime]$_ -gt $now.AddHours(-24) }); if (-not $state[$k].Count) { $state.Remove($k) } }

# ---------------------------------------------------------------- 4. decide and act
$results = [System.Collections.Generic.List[object]]::new()
function Add-Result($server, $service, $result) { $results.Add([pscustomobject]@{ Time = $now.ToString('s'); Server = $server; Service = $service; Result = $result }) }
$done = 0
foreach ($x in ($stopped | Sort-Object Server, Service)) {
    $key = "$($x.Server)|$($x.Service)".ToLower()
    $tries = if ($state.ContainsKey($key)) { @($state[$key]).Count } else { 0 }
    if ($x.Service -notmatch $RestartServices)                       { continue }   # not ours to restart: the alert handles it
    if ($Exclude | Where-Object { $x.Server -like $_ })              { Add-Result $x.Server $x.Service 'SKIPPED: server excluded'; continue }
    if (Test-Silenced $x.Server $x.Service)                         { Add-Result $x.Server $x.Service 'SKIPPED: silenced in Alertmanager'; continue }
    if ($tries -ge $MaxAttempts)                                    { Add-Result $x.Server $x.Service "GAVE UP: $tries tries in 24h - needs a person"; continue }
    if ($done -ge $MaxPerRun)                                       { Add-Result $x.Server $x.Service "QUEUED: over -MaxPerRun $MaxPerRun"; continue }
    if (-not $Apply)                                                { Add-Result $x.Server $x.Service 'WOULD RESTART (dry run)'; continue }
    $done++
    $state[$key] = @($(if ($state.ContainsKey($key)) { $state[$key] })) + @($now.ToString('o'))
    try {
        $out = Invoke-Command -ComputerName $x.Server -ArgumentList $x.Service -ErrorAction Stop -ScriptBlock {
            param($name)
            $s = Get-Service -Name $name -ErrorAction Stop
            if ($s.StartType -ne 'Automatic') { return "SKIPPED: start type is now $($s.StartType)" }
            if ($s.Status -eq 'Running') { return 'OK: already running again' }
            Start-Service -Name $name -ErrorAction Stop
            $s.WaitForStatus('Running', [TimeSpan]::FromSeconds(60))
            "OK: restarted ($((Get-Service -Name $name).Status))"
        }
        Add-Result $x.Server $x.Service "$out (try $($tries + 1))"
    } catch {
        Add-Result $x.Server $x.Service "FAILED: $($_.Exception.Message) (try $($tries + 1))"
    }
}

# ---------------------------------------------------------------- 5. save, log, NOC
($state | ConvertTo-Json -Depth 3) | Set-Content $statePath
if ($results.Count) { $results | Export-Csv $logPath -NoTypeInformation -Append }
$results | Format-Table Server, Service, Result -AutoSize -Wrap | Out-String -Width 200 | Write-Host
Write-Host ("{0}: {1} stopped watched service(s) found, {2} action(s). Log: {3}" -f $(if ($Apply) { 'APPLY' } else { 'DRY RUN' }), $stopped.Count, $results.Count, $logPath) -ForegroundColor Cyan

if ($Apply -and -not $SkipNoc) {
    function Esc($v) { "$v".Replace('\', '\\').Replace('"', '\"') }
    $lines = @('# TYPE service_autofix_result gauge')
    foreach ($x in $results) {
        $kind = switch -Regex ($x.Result) { '^OK' { 'ok' } '^FAILED' { 'failed' } '^GAVE UP' { 'gave_up' } '^SKIPPED' { 'skipped' } default { 'queued' } }
        $lines += "service_autofix_result{server=`"$(Esc $x.Server)`",service=`"$(Esc $x.Service)`",result=`"$kind`",detail=`"$(Esc ($x.Result -replace '\s+', ' '))`"} 1"
    }
    $today = @(); if (Test-Path $logPath) { $today = @(Import-Csv $logPath) }
    $lines += "service_autofix_restarts_today $(@($today | Where-Object Result -like 'OK: restarted*').Count)"
    $lines += "service_autofix_failed_today $(@($today | Where-Object Result -like 'FAILED*').Count)"
    $lines += "service_autofix_last_run_timestamp $([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
    $pf = $null
    try {
        $pf = Start-Process kubectl -ArgumentList 'port-forward', '-n', 'monitoring', 'svc/pushgateway', '19091:9091' -PassThru -WindowStyle Hidden
        Start-Sleep -Seconds 3
        Invoke-RestMethod -Uri 'http://127.0.0.1:19091/metrics/job/service_autofix' -Method Put -Body (($lines -join "`n") + "`n") -ContentType 'text/plain' | Out-Null
    } catch { Write-Warning "Could not update the NOC tiles: $($_.Exception.Message)" }
    finally { if ($pf -and -not $pf.HasExited) { Stop-Process -Id $pf.Id -Force } }
}

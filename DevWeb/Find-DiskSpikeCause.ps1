<#
.SYNOPSIS
  Finds what makes the C: drive stall on the dev web servers (devweb05, devweb06). Run from your PC as an admin
  on those servers (PowerShell remoting). Nothing is changed except -Start/-Stop, which add/remove a performance log.

.EXAMPLE
  .\Find-DiskSpikeCause.ps1 -Inventory          # scheduled tasks, AV scan, maintenance window, disk errors near the spike times
  .\Find-DiskSpikeCause.ps1 -Start              # record per-process disk I/O every 15 s for 48 h (C:\PerfLogs\CABI-DiskSpike)
  .\Find-DiskSpikeCause.ps1 -Report             # after the next spike: which processes did the I/O when C: was busy
  .\Find-DiskSpikeCause.ps1 -Stop               # stop the recording early (files stay in C:\PerfLogs\CABI-DiskSpike; -Report still reads them)
  Don't run -Report straight after -Start: wait until a slow spell has happened (e.g. next morning).
#>
[CmdletBinding()]
param(
    [string[]]$ComputerName = @('devweb05', 'devweb06'),
    [string[]]$SpikeTimes   = @('01:40', '02:10', '05:10', '05:30', '09:40', '19:40'),   # UK time, from Grafana 8-9 Dec
    [int]$WindowMinutes     = 25,
    [switch]$Inventory, [switch]$Start, [switch]$Report, [switch]$Stop
)
if (-not ($Inventory -or $Start -or $Report -or $Stop)) { $Inventory = $true }
$SetName = 'CABI-DiskSpike'

if ($Inventory) {
    $res = Invoke-Command -ComputerName $ComputerName -ArgumentList $SpikeTimes, $WindowMinutes -ScriptBlock {
        param([string[]]$Times, [int]$Win)
        $near = {
            param($t)
            if (-not $t) { return $false }
            $t = [datetime]$t
            if ($t.Year -lt 2000) { return $false }
            foreach ($s in $Times) {
                $h, $m = $s.Split(':'); $d = [math]::Abs(($t.Hour * 60 + $t.Minute) - ([int]$h * 60 + [int]$m))
                if ([math]::Min($d, 1440 - $d) -le $Win) { return $true }
            }
            $false
        }
        $out = [ordered]@{ Server = $env:COMPUTERNAME }

        # 1. scheduled tasks that last ran, or are set to run, near a spike time
        $since = (Get-Date).AddDays(-2)
        $tasks = foreach ($t in Get-ScheduledTask | Where-Object { $_.State -ne 'Disabled' -and $_.TaskPath -notmatch 'RemoteApp and Desktop' }) {
            $i = $t | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
            if ($i.LastRunTime -and ([datetime]$i.LastRunTime) -gt $since -and (& $near $i.LastRunTime)) {
                [pscustomobject]@{ Task = ($t.TaskPath + $t.TaskName); LastRun = $i.LastRunTime; NextRun = $i.NextRunTime
                    Action = (($t.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' ; ').Trim() }
            }
        }
        $out.TasksNearSpikes = $tasks | Sort-Object { $_.LastRun.TimeOfDay }

        # 2. task history inside the spike windows (only if the TaskScheduler history log is on); frequent housekeeping tasks left out
        $hist = Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-TaskScheduler/Operational'; Id = 100, 102; StartTime = $since } -ErrorAction SilentlyContinue |
            Where-Object { (& $near $_.TimeCreated) -and $_.Properties[0].Value -notmatch 'windows_exporter textfile|GoogleUpdater|MicrosoftEdgeUpdate|Trend Micro Endpoint Basecamp|Sysmon Update|CertificateServicesClient|ExploitGuard|Device Install Group Policy|Consolidator' } |
            ForEach-Object { [pscustomobject]@{ Time = $_.TimeCreated; Event = $(if ($_.Id -eq 100) { 'started' } else { 'finished' }); Task = $_.Properties[0].Value } }
        $out.TaskHistoryInWindows = $hist | Sort-Object Time

        # 3. Defender scan schedule, Windows automatic maintenance time, other AV
        $mp = Get-MpPreference -ErrorAction SilentlyContinue
        if ($mp) { $out.DefenderScan = "day=$($mp.ScanScheduleDay) (0=every day, 8=never) time=$([timespan]::FromMinutes($mp.ScanScheduleTime.TotalMinutes)) quick=$($mp.ScanScheduleQuickScanTime) realtime=$(-not $mp.DisableRealtimeMonitoring)" }
        $mt = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\Maintenance' -ErrorAction SilentlyContinue
        $out.AutoMaintenance = if ($mt.ActivationBoundary) { "starts $(([datetime]$mt.ActivationBoundary).ToString('HH:mm')) daily (Windows default 02:00)" } else { 'default (02:00)' }
        $out.OtherAgents = (Get-Service | Where-Object { $_.Status -eq 'Running' -and $_.Name -match '(?i)ds_agent|TMBM|McShield|mfe|masvc|macmnsvc|Datadog|Heimdal|FCT|FA_Scheduler|Veeam|Sense|WinDefend|Sql' } | ForEach-Object Name) -join ', '

        # 4. disk / storage warnings in the System log in the last 2 days
        $disk = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 7, 51, 129, 153, 157; StartTime = $since } -ErrorAction SilentlyContinue |
            ForEach-Object { [pscustomobject]@{ Time = $_.TimeCreated; Id = $_.Id; Source = $_.ProviderName; Msg = ($_.Message -split "`n")[0] } }
        $out.DiskEvents = $disk | Sort-Object Time

        # 5. IIS logs (big, uncompressed log folders on C: are a common cause) and the biggest folders on C:
        $iisLog = 'C:\inetpub\logs\LogFiles'
        if (Test-Path $iisLog) {
            $f = Get-ChildItem $iisLog -Recurse -File -ErrorAction SilentlyContinue
            $out.IisLogs = '{0} files, {1:N1} GB, oldest {2:yyyy-MM-dd}' -f $f.Count, (($f | Measure-Object Length -Sum).Sum / 1GB), ($f | Sort-Object LastWriteTime | Select-Object -First 1).LastWriteTime
        }
        $out.CFreeGB = [math]::Round((Get-PSDrive C).Free / 1GB, 1)
        [pscustomobject]$out
    }
    foreach ($r in $res) {
        Write-Host "`n================ $($r.Server) ================" -ForegroundColor Cyan
        Write-Host "Scheduled tasks that last ran near the spike times ($($SpikeTimes -join ', ') +/- $WindowMinutes min):" -ForegroundColor Yellow
        if ($r.TasksNearSpikes) { $r.TasksNearSpikes | Format-Table Task, LastRun, NextRun, Action -AutoSize -Wrap | Out-Host } else { Write-Host '  none' }
        Write-Host 'Task starts/finishes inside the spike windows (last 2 days):' -ForegroundColor Yellow
        if ($r.TaskHistoryInWindows) { $r.TaskHistoryInWindows | Format-Table -AutoSize | Out-Host } else { Write-Host '  none recorded (the task history log may be off: wevtutil sl Microsoft-Windows-TaskScheduler/Operational /e:true)' }
        Write-Host "Defender scan:    $($r.DefenderScan)"
        Write-Host "Auto maintenance: $($r.AutoMaintenance)"
        Write-Host "Agents running:   $($r.OtherAgents)"
        Write-Host "IIS logs:         $($r.IisLogs)"
        Write-Host "C: free:          $($r.CFreeGB) GB"
        Write-Host 'Disk warnings in the System log (last 2 days):' -ForegroundColor Yellow
        if ($r.DiskEvents) { $r.DiskEvents | Format-Table Time, Id, Source, Msg -AutoSize -Wrap | Out-Host } else { Write-Host '  none' }
    }
}

if ($Start) {
    Invoke-Command -ComputerName $ComputerName -ArgumentList $SetName -ScriptBlock {
        param($Set)
        $cf = "$env:TEMP\$Set.txt"
        @('\Process(*)\IO Read Bytes/sec', '\Process(*)\IO Write Bytes/sec', '\Process(*)\% Processor Time',
          '\LogicalDisk(C:)\% Idle Time', '\LogicalDisk(C:)\Avg. Disk sec/Transfer', '\LogicalDisk(C:)\Current Disk Queue Length',
          '\LogicalDisk(E:)\% Idle Time', '\Memory\Available MBytes') | Set-Content $cf
        logman stop $Set 2>$null | Out-Null; logman delete $Set 2>$null | Out-Null
        New-Item -ItemType Directory -Force "C:\PerfLogs\$Set" | Out-Null
        logman create counter $Set -cf $cf -si 00:00:15 -f bin -cnf 01:00:00 -v nnnnnn -o "C:\PerfLogs\$Set\disk" -rf 48:00:00 | Out-Null
        logman start $Set | Out-Null
        "$env:COMPUTERNAME : recording started (15 s samples, a new file every hour, stops by itself after 48 h, C:\PerfLogs\$Set). Run -Report after the next slow spell (files are readable once their hour has finished)."
    }
}

if ($Report) {
    $res = Invoke-Command -ComputerName $ComputerName -ArgumentList $SetName -ScriptBlock {
        param($Set)
        $files = Get-ChildItem "C:\PerfLogs\$Set\*.blg" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime
        $done = $files | Where-Object { $_.LastWriteTime -lt (Get-Date).AddMinutes(-2) -and $_.Length -gt 0 }
        if (-not $files) { return "$env:COMPUTERNAME : no recording found - run -Start first" }
        if (-not $done) { return "$env:COMPUTERNAME : recording is running but its first hourly file isn't finished yet - try again after $((($files[0].CreationTime).AddHours(1)).ToString('HH:mm'))" }
        $data = Import-Counter -Path $done.FullName -ErrorAction SilentlyContinue
        if (-not $data) { return "$env:COMPUTERNAME : couldn't read the recording files in C:\PerfLogs\$Set" }
        $busy = foreach ($s in $data) {
            $idle = ($s.CounterSamples | Where-Object Path -like '*logicaldisk(c:)\% idle time').CookedValue
            $lat  = ($s.CounterSamples | Where-Object Path -like '*logicaldisk(c:)\avg. disk sec/transfer').CookedValue
            if ($idle -lt 20 -or $lat -gt 0.1) {
                $top = $s.CounterSamples | Where-Object { $_.Path -match '\\process\((.+)\)\\io (read|write) bytes/sec' -and $_.InstanceName -notin '_total', 'idle' } |
                    Group-Object InstanceName | ForEach-Object { [pscustomobject]@{ P = $_.Name; MBs = ($_.Group | Measure-Object CookedValue -Sum).Sum / 1MB } } |
                    Sort-Object MBs -Descending | Select-Object -First 3
                [pscustomobject]@{ Time = $s.Timestamp; CIdlePct = [math]::Round($idle); LatencyMs = [math]::Round($lat * 1000)
                    TopProcesses = ($top | ForEach-Object { '{0} {1:N1} MB/s' -f $_.P, $_.MBs }) -join ', ' }
            }
        }
        $sum = $busy | ForEach-Object { $_.TopProcesses -split ', ' | Select-Object -First 1 } | ForEach-Object { ($_ -split ' ')[0] } | Group-Object | Sort-Object Count -Descending | Select-Object -First 5
        [pscustomobject]@{ Server = $env:COMPUTERNAME; From = $data[0].Timestamp; To = $data[-1].Timestamp; Busy = $busy; Culprits = $sum }
    }
    foreach ($r in $res) {
        if ($r -is [string]) { Write-Host $r; continue }
        Write-Host "`n================ $($r.Server)  ($($r.From) to $($r.To)) ================" -ForegroundColor Cyan
        if (-not $r.Busy) { Write-Host '  C: was never busy in this recording - wait for the next spike and run -Report again'; continue }
        Write-Host 'Process doing the most disk I/O while C: was busy (count of 15 s samples):' -ForegroundColor Yellow
        $r.Culprits | ForEach-Object { '  {0,-30} {1} samples' -f $_.Name, $_.Count }
        Write-Host 'Busy samples (first 40):' -ForegroundColor Yellow
        $r.Busy | Select-Object -First 40 | Format-Table Time, CIdlePct, LatencyMs, TopProcesses -AutoSize -Wrap | Out-Host
    }
}

if ($Stop) {
    Invoke-Command -ComputerName $ComputerName -ArgumentList $SetName -ScriptBlock {
        param($Set) logman stop $Set 2>$null | Out-Null; logman delete $Set 2>$null | Out-Null
        "$env:COMPUTERNAME : recording stopped (files kept in C:\PerfLogs\$Set - -Report still works on them)"
    }
}

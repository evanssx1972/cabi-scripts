<#
.SYNOPSIS
  Adds Hyper-V monitoring to the Hyper-V hosts (default HQ-HV1-01, HQ-HV1-02, AS-HV001, AS-HV002).
  Run from your PC as a domain admin (WinRM to the hosts), in PowerShell:
      cd C:\scripts\HyperV;  .\Install-HyperVMonitoring.ps1 -WhatIf      # shows what would change
      cd C:\scripts\HyperV;  .\Install-HyperVMonitoring.ps1              # does it
      cd C:\scripts\HyperV;  .\Install-HyperVMonitoring.ps1 -Remove      # ROLLBACK: removes the task and the .prom file
.DESCRIPTION
  Per host:
   1. windows_exporter: checks its textfile collector is on. If it is not, adds it to the service command line and
      restarts windows_exporter (about 15 s without metrics for that host - VMs are not affected). If the exporter does
      not come back, the old command line is put back automatically. The old command line is saved to
      C:\ProgramData\CABI\windows_exporter\imagepath-before-hyperv.txt.
   2. Copies cabi-hyperv-textfile.ps1 and schedules it every 5 minutes as SYSTEM ("CABI Hyper-V textfile").
   3. Runs it once and prints what it found.
  Changes nothing in Hyper-V or the cluster - the collector only runs Get-* cmdlets. Re-running is safe.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string[]]$ComputerName = @('HQ-HV1-01', 'HQ-HV1-02', 'AS-HV001', 'AS-HV002'),
    [string]$TextfileScript = (Join-Path $PSScriptRoot 'cabi-hyperv-textfile.ps1'),
    [switch]$Remove
)
$ErrorActionPreference = 'Stop'
if (-not $Remove -and -not (Test-Path $TextfileScript)) { throw "Missing $TextfileScript" }
$scriptText = if (-not $Remove) { Get-Content -Raw $TextfileScript } else { '' }
$task = 'CABI Hyper-V textfile'
$prom = 'C:\Program Files\windows_exporter\textfile_inputs\cabi_hyperv.prom'
$dest = 'C:\ProgramData\CABI\windows_exporter\cabi-hyperv-textfile.ps1'

$results = foreach ($c in $ComputerName) {
    $r = [pscustomobject]@{ Host = $c; Exporter = ''; Textfile = '' }
    Write-Host "`n== $c" -ForegroundColor Cyan
    try {
        if (-not (Test-WSMan -ComputerName $c -ErrorAction SilentlyContinue)) { throw 'WinRM not reachable' }
        $sess = New-PSSession -ComputerName $c
        try {
            if ($Remove) {
                if ($PSCmdlet.ShouldProcess($c, "remove task '$task' and $prom")) {
                    Invoke-Command -Session $sess -ArgumentList $task, $prom, $dest {
                        param($task, $prom, $dest)
                        Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
                        Remove-Item $prom, $dest -Force -ErrorAction SilentlyContinue
                    }
                }
                $r.Exporter = 'unchanged (restore the old command line from imagepath-before-hyperv.txt only if needed)'; $r.Textfile = 'REMOVED'
                Write-Host '  removed task and metrics file'; $r; continue
            }

            # ---- 1. textfile collector on?
            $exp = Invoke-Command -Session $sess -ArgumentList ([bool]$WhatIfPreference) {
                param($whatIf)
                $ErrorActionPreference = 'Stop'
                $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\windows_exporter'
                if (-not (Test-Path $key)) { return 'NOT INSTALLED - run Deploy-WindowsExporter.ps1 first' }
                $get = { try { (Invoke-WebRequest -UseBasicParsing 'http://localhost:9182/metrics' -TimeoutSec 60).Content } catch { '' } }
                $m = & $get
                if ($m -match 'windows_exporter_collector_success\{collector="textfile"\}') { return 'textfile collector already on' }
                $old = (Get-ItemProperty $key).ImagePath
                if ($old -match '--collectors\.enabled[ =]"?([^" ]+)"?') { $new = $old.Replace($Matches[1], $Matches[1] + ',textfile') }
                else { $new = $old -replace '(windows_exporter\.exe"?)', '$1 --collectors.enabled cpu,cpu_info,logical_disk,memory,net,os,physical_disk,service,system,textfile' }
                if ($whatIf) { return "WOULD add textfile collector and restart windows_exporter. New command line: $new" }
                New-Item -ItemType Directory -Force -Path 'C:\ProgramData\CABI\windows_exporter', 'C:\Program Files\windows_exporter\textfile_inputs' | Out-Null
                Set-Content 'C:\ProgramData\CABI\windows_exporter\imagepath-before-hyperv.txt' $old -Encoding ascii
                Set-ItemProperty $key -Name ImagePath -Value $new
                try { Restart-Service windows_exporter -Force } catch { }
                Start-Sleep -Seconds 15
                if ((& $get) -notmatch 'collector="textfile"') {
                    Set-ItemProperty $key -Name ImagePath -Value $old
                    try { Restart-Service windows_exporter -Force } catch { }
                    return 'ROLLED BACK - windows_exporter did not start with textfile on (old command line restored)'
                }
                'textfile collector turned on (windows_exporter restarted)'
            }
            $r.Exporter = $exp; Write-Host "  exporter : $exp"
            if ($exp -like 'NOT INSTALLED*' -or $exp -like 'ROLLED BACK*') { $r; continue }

            # ---- 2. collector script + scheduled task
            if ($PSCmdlet.ShouldProcess($c, "install scheduled task '$task' (every 5 minutes, SYSTEM)")) {
                Invoke-Command -Session $sess { New-Item -ItemType Directory -Force -Path 'C:\ProgramData\CABI\windows_exporter' | Out-Null }
                # Send the script text in a normal remote command (Copy-Item -ToSession fails over the Silwood WAN link)
                Invoke-Command -Session $sess -ArgumentList $dest, $scriptText { param($d, $c) [System.IO.File]::WriteAllText($d, $c, [System.Text.UTF8Encoding]::new($true)) }
                Invoke-Command -Session $sess -ArgumentList $task, $dest, $prom {
                    param($task, $dest, $prom)
                    $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$dest`""
                    $trg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
                    $set = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 4) -StartWhenAvailable -MultipleInstances IgnoreNew
                    Register-ScheduledTask -TaskName $task -Action $act -Trigger $trg -Settings $set -User 'SYSTEM' -RunLevel Highest -Force | Out-Null
                    Remove-Item $prom -ErrorAction SilentlyContinue
                    Start-ScheduledTask -TaskName $task
                }
                # ---- 3. check
                $chk = Invoke-Command -Session $sess -ArgumentList $prom {
                    param($f)
                    for ($i = 0; $i -lt 18 -and -not (Test-Path $f); $i++) { Start-Sleep -Seconds 5 }
                    if (-not (Test-Path $f)) { return 'NOT WRITTEN after 90 s - run the script by hand with -Print to see why' }
                    $t = Get-Content $f
                    $bad = @($t | Where-Object { $_ -match 'section_ok\{.*\} 0$' } | ForEach-Object { $_ -replace '.*section="([^"]+)".*', '$1' })
                    $vms = ($t | Where-Object { $_ -match '^cabi_hyperv_vms_total' }) -replace '.* ', ''
                    $rep = ($t | Where-Object { $_ -match '^cabi_hyperv_replication_vms' }) -replace '.* ', ''
                    $cl = @($t | Where-Object { $_ -match '^cabi_hyperv_cluster_node_up' }).Count
                    "OK - $(@($t).Count) lines, $vms VMs, $rep replicated" + $(if ($cl) { ", cluster facts reported here ($cl nodes)" }) + $(if ($bad) { "; sections FAILED: $($bad -join ', ')" })
                }
                $r.Textfile = $chk; Write-Host "  textfile : $chk"
            }
        } finally { Remove-PSSession $sess }
    } catch { $r.Exporter = "FAILED: $($_.Exception.Message)"; Write-Host "  FAILED: $($_.Exception.Message)" -ForegroundColor Red }
    $r
}
$results | Format-Table -AutoSize -Wrap

<#
.SYNOPSIS
  Reboot Windows servers one at a time, with checks before and after. For Nessus "Microsoft Windows Update Reboot Required"
  (updates installed but not active until a restart).
.DESCRIPTION
  Default = REPORT ONLY (changes nothing): uptime, why a reboot is pending, who is logged on, and the automatic services running now.
  -Reboot: for each server IN TURN - saves the list of running automatic services, restarts it, waits until PowerShell answers
  again (up to 15 minutes), then lists any automatic service that was running before and is not now, and whether a reboot is
  still pending. Stops at the first server that does not come back, so the rest are left alone.
  Snapshots: C:\Scripts\SOC\reboot-snapshots\<server>-<time>-before.json
.EXAMPLE
  .\Invoke-SafeReboot.ps1 -ComputerName DATAPREP01,DEVDB01,UK-FTP1            # report
  .\Invoke-SafeReboot.ps1 -ComputerName UK-FTP1 -Reboot                         # one server
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string[]]$ComputerName, [switch]$Reboot, [int]$TimeoutMinutes = 15)
$snapDir = 'C:\Scripts\SOC\reboot-snapshots'; New-Item -ItemType Directory -Path $snapDir -Force | Out-Null
$facts = {
    $os = Get-CimInstance Win32_OperatingSystem
    $why = @()
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $why += 'Windows component update' }
    if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $why += 'Windows Update' }
    if ((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations) { $why += 'file renames' }
    $users = (quser 2>$null | Select-Object -Skip 1 | ForEach-Object { ($_ -replace '^\s*>?', '' -split '\s+')[0] }) -join ', '
    $svc = Get-CimInstance Win32_Service -Filter "StartMode='Auto' AND State='Running'" | Select-Object -ExpandProperty Name
    [pscustomobject]@{ Server = $env:COMPUTERNAME; LastBoot = $os.LastBootUpTime; UptimeDays = [math]::Round(((Get-Date) - $os.LastBootUpTime).TotalDays, 1)
                       RebootPending = $(if ($why) { $why -join ', ' } else { 'no' }); LoggedOn = $(if ($users) { $users } else { '-' }); AutoServicesRunning = $svc }
}
function Show($r) { $r | Select-Object Server, LastBoot, UptimeDays, RebootPending, LoggedOn, @{n = 'AutoSvcRunning'; e = { @($_.AutoServicesRunning).Count } } | Format-Table -AutoSize }
if (-not $Reboot) {
    $all = foreach ($c in $ComputerName) { try { Invoke-Command -ComputerName $c -ScriptBlock $facts -ErrorAction Stop } catch { [pscustomobject]@{ Server = $c; RebootPending = "ERROR: $($_.Exception.Message.Split([Environment]::NewLine)[0])" } } }
    Show $all; 'REPORT ONLY - nothing changed. Anyone under LoggedOn will be disconnected by a reboot.'; return
}
foreach ($c in $ComputerName) {
    Write-Host "`n=== $c" -ForegroundColor Cyan
    try { $before = Invoke-Command -ComputerName $c -ScriptBlock $facts -ErrorAction Stop } catch { Write-Warning "$c not reachable - skipped. $($_.Exception.Message)"; continue }
    Show $before
    $snap = Join-Path $snapDir ("{0}-{1}-before.json" -f $c, (Get-Date -Format 'yyyyMMdd-HHmm')); $before | ConvertTo-Json -Depth 3 | Set-Content $snap
    Write-Host "Snapshot: $snap. Restarting $c (started $(Get-Date -Format 'HH:mm:ss'))..."
    try { Restart-Computer -ComputerName $c -Force -Wait -For PowerShell -Timeout ($TimeoutMinutes * 60) -Delay 10 -ErrorAction Stop }
    catch { Write-Warning "$c did not answer PowerShell within $TimeoutMinutes minutes - STOPPING here; the remaining servers were not touched. Check its console (Hyper-V / vCenter)."; break }
    Start-Sleep -Seconds 60                                                     # let delayed-start services come up
    $after = Invoke-Command -ComputerName $c -ScriptBlock $facts
    $missing = @($before.AutoServicesRunning | Where-Object { $_ -notin @($after.AutoServicesRunning) })
    Write-Host "Back at $(Get-Date -Format 'HH:mm:ss'). Last boot now $($after.LastBoot). Reboot still pending: $($after.RebootPending)"
    if ($missing) { Write-Warning ("Automatic services running before but NOT now on {0}: {1}`n  Start them with: Invoke-Command -ComputerName {0} {{ Start-Service {2} }}" -f $c, ($missing -join ', '), ($missing -join ',')) }
    else { Write-Host "All $(@($before.AutoServicesRunning).Count) automatic services that were running are running again." -ForegroundColor Green }
}

<#
.SYNOPSIS
  Extra Windows Server health metrics for Grafana, read by windows_exporter's textfile collector.
.DESCRIPTION
  Runs every 15 minutes as SYSTEM (scheduled task "CABI windows_exporter textfile").
  Writes cabi.prom into the windows_exporter textfile directory:
    cabi_reboot_pending{reason}            1 if a reboot is pending for that reason
    cabi_reboot_pending_any                1 if any reboot is pending
    cabi_eventlog_events_24h{log,level}    Error / Critical events in System and Application in the last 24 hours
    cabi_eventlog_top_source_24h{log,source,level}  the noisiest sources (top 5 per log)
    cabi_service_auto_stopped{name,display_name}    Automatic services that are not running
                                                    (delayed-start and trigger-start services are ignored)
    cabi_boot_time_seconds                 last boot (Unix time)
    cabi_textfile_last_run_timestamp_seconds / cabi_textfile_up
  Read-only: it only reads the registry, event logs and service list.
#>
[CmdletBinding()]
param(
    [string]$OutDir = "$env:ProgramFiles\windows_exporter\textfile_inputs",
    # automatic services that normally stop on their own - not reported
    [string[]]$IgnoreServices = @('gupdate','gupdatem','edgeupdate','edgeupdatem','MapsBroker','sppsvc','RemoteRegistry','TrustedInstaller',
                                  'CDPSvc','tiledatamodelsvc','ShellHWDetection','WbioSrvc','clr_optimization_*','BITS','wuauserv',
                                  'GoogleUpdater*','MicrosoftEdgeElevationService','SysMain','UsoSvc','DoSvc','dmwappushservice')
)
$ErrorActionPreference = 'Stop'
$lines = [System.Collections.Generic.List[string]]::new()
$ok = 1
function Esc([string]$s) { if ($null -eq $s) { return '' }; ($s -replace '\\', '\\' -replace '"', '\"' -replace "[`r`n`t]", ' ') }
function Add([string]$name, [hashtable]$labels, $value) {
    $l = ''
    if ($labels -and $labels.Count) { $l = '{' + (($labels.GetEnumerator() | Sort-Object Name | ForEach-Object { '{0}="{1}"' -f $_.Name, (Esc $_.Value) }) -join ',') + '}' }
    $lines.Add("$name$l $value")
}

# ---- reboot pending
try {
    $reasons = [ordered]@{
        'component_servicing' = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
        'windows_update'      = Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
        'file_rename'         = [bool]((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations)
        'computer_rename'     = ((Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ActiveComputerName').ComputerName -ne
                                 (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\ComputerName\ComputerName').ComputerName)
    }
    try { $ccm = Invoke-CimMethod -Namespace 'root\ccm\ClientSDK' -ClassName CCM_ClientUtilities -MethodName DetermineIfRebootPending -ErrorAction Stop
          $reasons['sccm'] = [bool]($ccm.RebootPending -or $ccm.IsHardRebootPending) } catch { }
    $any = 0
    foreach ($k in $reasons.Keys) { $v = [int][bool]$reasons[$k]; if ($v) { $any = 1 }; Add 'cabi_reboot_pending' @{reason = $k} $v }
    Add 'cabi_reboot_pending_any' $null $any
} catch { $ok = 0; Write-Warning "reboot check: $_" }

# ---- event log errors (Level 1 = Critical, 2 = Error), last 24 hours
$since = (Get-Date).AddHours(-24)
foreach ($log in 'System', 'Application') {
    try {
        $ev = @(Get-WinEvent -FilterHashtable @{ LogName = $log; Level = 1, 2; StartTime = $since } -ErrorAction SilentlyContinue)
        Add 'cabi_eventlog_events_24h' @{log = $log; level = 'critical'} (@($ev | Where-Object Level -eq 1)).Count
        Add 'cabi_eventlog_events_24h' @{log = $log; level = 'error'}    (@($ev | Where-Object Level -eq 2)).Count
        $ev | Group-Object ProviderName | Sort-Object Count -Descending | Select-Object -First 5 | ForEach-Object {
            Add 'cabi_eventlog_top_source_24h' @{log = $log; source = $_.Name} $_.Count
        }
    } catch { $ok = 0; Write-Warning "event log ${log}: $_" }
}

# ---- automatic services not running (ignores delayed-start and trigger-start services)
try {
    $svcKey = 'HKLM:\SYSTEM\CurrentControlSet\Services'
    Get-CimInstance Win32_Service -Filter "StartMode='Auto' AND State<>'Running'" | Where-Object {
        $n = $_.Name
        -not $_.DelayedAutoStart -and
        -not (Test-Path "$svcKey\$n\TriggerInfo") -and
        -not ($IgnoreServices | Where-Object { $n -like $_ })
    } | ForEach-Object { Add 'cabi_service_auto_stopped' @{name = $_.Name; display_name = $_.DisplayName} 1 }
} catch { $ok = 0; Write-Warning "services: $_" }

# ---- boot time
try {
    $boot = (Get-CimInstance Win32_OperatingSystem).LastBootUpTime.ToUniversalTime()
    Add 'cabi_boot_time_seconds' $null ([int64]($boot - [datetime]'1970-01-01').TotalSeconds)
} catch { $ok = 0 }

Add 'cabi_textfile_up' $null $ok
Add 'cabi_textfile_last_run_timestamp_seconds' $null ([int64]((Get-Date).ToUniversalTime() - [datetime]'1970-01-01').TotalSeconds)

# write atomically (temp file then rename) as UTF-8 without BOM, LF line endings
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$tmp = Join-Path $OutDir 'cabi.prom.tmp'
# lines of one metric must be next to each other in the file
$sorted = $lines | Sort-Object { ($_ -split '[{ ]', 2)[0] }, { $_ }
[System.IO.File]::WriteAllText($tmp, (($sorted -join "`n") + "`n"), [System.Text.UTF8Encoding]::new($false))
Move-Item -Path $tmp -Destination (Join-Path $OutDir 'cabi.prom') -Force

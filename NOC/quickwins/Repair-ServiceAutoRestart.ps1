<#
  Clears ServiceAutoRestartNotRunning: checks the scheduled task 'CABI service auto-restart' on HQ-AUTO1 and, with -Fix, starts it.
    .\Repair-ServiceAutoRestart.ps1          READ-ONLY: task state, last run, last result, next run, last output file
    .\Repair-ServiceAutoRestart.ps1 -Fix     enables the task if disabled and runs it now, then shows the result
  Impact: the task only restarts Windows services that are stopped and set to Automatic - the same as it normally does every 5 min.
#>
param([string]$ComputerName = 'HQ-AUTO1', [string]$TaskName = 'CABI service auto-restart', [switch]$Fix)
Invoke-Command -ComputerName $ComputerName -ArgumentList $TaskName, $Fix.IsPresent {
    param($TaskName, $Fix)
    $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if (-not $t) { "Task '$TaskName' NOT FOUND on $env:COMPUTERNAME. Tasks with 'service' in the name:"; Get-ScheduledTask | ? TaskName -match 'service' | ft TaskName, State -AutoSize | Out-String; return }
    $show = { $i = Get-ScheduledTaskInfo -TaskName $TaskName; $t = Get-ScheduledTask -TaskName $TaskName
        [pscustomobject]@{ Task = $TaskName; State = $t.State; LastRun = $i.LastRunTime; LastResult = ('0x{0:X}' -f $i.LastTaskResult); NextRun = $i.NextRunTime;
                           RunAs = $t.Principal.UserId; Action = ($t.Actions | % { "$($_.Execute) $($_.Arguments)" }) -join '; ' } | fl | Out-String }
    "== $env:COMPUTERNAME"; & $show
    $out = 'D:\ScriptOutput\service-remediation'
    if (Test-Path $out) { "Newest output files:"; Get-ChildItem $out -File | Sort LastWriteTime -Desc | Select -First 3 | ft Name, LastWriteTime, Length -AutoSize | Out-String }
    if (-not $Fix) { "Read-only. LastResult 0x0 = OK, 0x41301 = still running, anything else = failed. Use -Fix to enable and run it now."; return }
    if ($t.State -eq 'Disabled') { Enable-ScheduledTask -TaskName $TaskName | Out-Null; "Enabled the task." }
    Start-ScheduledTask -TaskName $TaskName; "Started - waiting 60 s..."; Start-Sleep 60; & $show
}

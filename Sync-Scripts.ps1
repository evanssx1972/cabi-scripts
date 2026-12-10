<#
  Sync-Scripts.ps1
  Keeps C:\Scripts in sync with its GitHub repo:
  commits any local changes, pulls the other laptop's changes, then pushes.
  Log: %LOCALAPPDATA%\Sync-Scripts.log

  Register it to run at logon and every hour (run once, in a normal PowerShell window):

    $action  = New-ScheduledTaskAction -Execute 'powershell.exe' `
               -Argument '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "C:\Scripts\Sync-Scripts.ps1"'
    $logon   = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
    $hourly  = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Hours 1)
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName 'Sync C-Scripts' -Action $action -Trigger $logon,$hourly -Settings $settings
#>
param([string]$Path = 'C:\Scripts')

$log = Join-Path $env:LOCALAPPDATA 'Sync-Scripts.log'
function Write-Log($msg) { "$(Get-Date -Format 's')  $msg" | Add-Content -Path $log }

Set-Location $Path

# 1. Commit anything changed on this laptop
git add -A
if (git status --porcelain) {
    git commit -q -m "Auto-sync from $env:COMPUTERNAME $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
    Write-Log 'Committed local changes'
}

# 2. Pull the other laptop's changes
$out = git pull --rebase 2>&1
if ($LASTEXITCODE -ne 0) {
    git rebase --abort 2>&1 | Out-Null
    Write-Log "PULL FAILED - fix by hand (same file edited on both laptops?): $out"
    exit 1
}

# 3. Push this laptop's commits
$out = git push 2>&1
if ($LASTEXITCODE -ne 0) { Write-Log "PUSH FAILED: $out"; exit 1 }

Write-Log 'Sync OK'
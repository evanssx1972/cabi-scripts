# ========================
# Configuration
# ========================

$To          = 'systems@cabi.org'
$From        = 'svc-reporter@cabi.org'
$SmtpServer  = 'mail.cabi.org'
$SmtpPort    = 25
$UseSsl      = $false

$SleepSecondsBetweenRuns = 20
$TotalRuns = 3

# Logging
$LogDirectory = 'C:\scripts'
if (-not (Test-Path -LiteralPath $LogDirectory)) {
    New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
}
$LogFile = Join-Path $LogDirectory ("AutoServiceStart-{0}-{1}.log" -f $env:COMPUTERNAME, (Get-Date -Format 'yyyyMMdd'))

function Write-Log {
    param([Parameter(Mandatory)][string] $Message)

    $timestamp = (Get-Date).ToString('u')
    $line = "[{0}] {1}" -f $timestamp, $Message
    Add-Content -LiteralPath $LogFile -Value $line
    Write-Host $line
}

function Get-AutoServices {
    Get-Service | Where-Object {
        $_.StartType -eq 'Automatic' -or $_.StartType -eq 'AutomaticDelayedStart'
    }
}

function Start-AutoServices {
    param(
        [Parameter(Mandatory=$true)]
        [System.ServiceProcess.ServiceController[]] $Services
    )

    $results = [System.Collections.Generic.List[object]]::new()

    foreach ($svc in $Services) {

        $entry = [ordered]@{
            Name         = $svc.Name
            DisplayName  = $svc.DisplayName
            StartType    = $svc.StartType
            StatusBefore = $svc.Status
            Action       = ''
            StatusAfter  = ''
            Error        = ''
        }

        if ($svc.Status -ne 'Running') {
            try {
                Start-Service -Name $svc.Name -ErrorAction Stop
                $svc.Refresh()
                $entry.Action      = 'Started'
                $entry.StatusAfter = $svc.Status

                Write-Log "Started: $($svc.DisplayName) ($($svc.Name))"
            }
            catch {
                $entry.Action      = 'Failed'
                try { $svc.Refresh() } catch {}
                $entry.StatusAfter = $svc.Status
                $entry.Error       = $_.Exception.Message

                Write-Log "FAILED: $($svc.DisplayName) ($($svc.Name)) :: $($entry.Error)"
            }
        }
        else {
            $entry.Action      = 'AlreadyRunning'
            $entry.StatusAfter = $svc.Status

            Write-Log "Already running: $($svc.DisplayName) ($($svc.Name))"
        }

        $results.Add([PSCustomObject]$entry) | Out-Null
    }

    return $results
}

function Format-RunReport {
    param(
        [int] $RunNumber,
        [datetime] $StartTime,
        [System.Collections.Generic.List[object]] $Results
    )

    $started = $Results | Where-Object { $_.Action -eq 'Started' }
    $already = $Results | Where-Object { $_.Action -eq 'AlreadyRunning' }
    $failed  = $Results | Where-Object { $_.Action -eq 'Failed' }

    $lines = @()
    $lines += "Auto-Service Start Report — Run $RunNumber on $env:COMPUTERNAME"
    $lines += "Started at: $StartTime"
    $lines += "Completed at: $(Get-Date)"
    $lines += ""
    $lines += "Summary:"
    $lines += "  Total Auto/Delayed services: $($Results.Count)"
    $lines += "  Started: $($started.Count)"
    $lines += "  Already Running: $($already.Count)"
    $lines += "  Failed: $($failed.Count)"
    $lines += ""

    if ($started.Count -gt 0) {
        $lines += "Started Services:"
        foreach ($s in $started | Sort-Object DisplayName) {
            $lines += "  - $($s.DisplayName) ($($s.Name))"
        }
        $lines += ""
    }

    if ($failed.Count -gt 0) {
        $lines += "Failed Services:"
        foreach ($f in $failed | Sort-Object DisplayName) {
            $err = if ($f.Error) { $f.Error } else { 'n/a' }
            $lines += "  - $($f.DisplayName) ($($f.Name)) :: $err"
        }
        $lines += ""
    }

    return ($lines -join [Environment]::NewLine)
}

function Send-ReportEmail {
    param(
        [string] $Subject,
        [string] $Body,
        [string] $To,
        [string] $From,
        [string] $SmtpServer,
        [string[]] $Attachments
    )

    try {
        Send-MailMessage `
            -To $To `
            -From $From `
            -Subject $Subject `
            -Body $Body `
            -SmtpServer $SmtpServer `
            -Attachments $Attachments `
            -Port $SmtpPort `
            -UseSsl:$UseSsl `
            -BodyAsHtml:$false
    }
    catch {
        Write-Log "Email failed: $($_.Exception.Message)"
    }
}

# ========================
# MAIN SCRIPT
# ========================

Write-Log "========== Auto-Service Start Script Launched =========="
Write-Log "Log file: $LogFile"

for ($run = 1; $run -le $TotalRuns; $run++) {

    Write-Log "----- Run $run of $TotalRuns -----"
    $startTime = Get-Date

    $services = Get-AutoServices
    $results  = Start-AutoServices -Services $services
    $report   = Format-RunReport -RunNumber $run -StartTime $startTime -Results $results

    # Append to log
    Add-Content -LiteralPath $LogFile -Value $report
    Add-Content -LiteralPath $LogFile -Value "`r`n"

    $subject = "[$env:COMPUTERNAME] Auto Services Report — Run $run of $TotalRuns"
    Send-ReportEmail -Subject $subject -Body $report -To $To -From $From -SmtpServer $SmtpServer -Attachments $LogFile

    Write-Log "Run $run complete — emailed report."

    if ($run -lt $TotalRuns) {
        Write-Log "Sleeping $SleepSecondsBetweenRuns seconds..."
        Start-Sleep -Seconds $SleepSecondsBetweenRuns
    }
}

Write-Log "All runs complete."
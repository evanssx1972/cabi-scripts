<#
  cabi-exchange-textfile.ps1 - Exchange health for Prometheus, via the windows_exporter textfile collector. Read-only.
  Runs every 15 minutes on each Exchange server as SYSTEM (scheduled task "CABI Exchange textfile", installed by
  Install-ExchangeMonitoring.ps1). Writes C:\Program Files\windows_exporter\textfile_inputs\cabi_exchange.prom
  Uses the Exchange Management Shell snap-in locally (Get-* cmdlets only). Test by hand in an elevated PowerShell:
      powershell -ExecutionPolicy Bypass -File C:\ProgramData\CABI\windows_exporter\cabi-exchange-textfile.ps1 -Print
  Sections: version, server component state (maintenance mode), mailbox databases (mounted, size, white space, mailboxes,
  last backup), database copies (DAG health, queues, content index), transport queues, mail flow (last 15 min),
  certificates, Managed Availability health sets.
#>
param([switch]$Print, [string]$OutDir = 'C:\Program Files\windows_exporter\textfile_inputs')
$ErrorActionPreference = 'Stop'
$start = Get-Date
$me = $env:COMPUTERNAME
$L = [System.Collections.Generic.List[string]]::new()
function Esc([object]$v) { $s = "$v"; if ($s.Length -gt 150) { $s = $s.Substring(0, 150) }; $s -replace '\\', '\\' -replace '"', '\"' -replace "[\r\n\t]", ' ' }
function M([string]$name, [hashtable]$labels, $value) {
    if ($null -eq $value -or "$value" -eq '') { return }
    $lab = ($labels.GetEnumerator() | Sort-Object Name | ForEach-Object { '{0}="{1}"' -f $_.Name, (Esc $_.Value) }) -join ','
    $v = [double]$value
    $L.Add(('cabi_exchange_{0}{{{1}}} {2}' -f $name, $lab, $v.ToString([System.Globalization.CultureInfo]::InvariantCulture)))
}
function Ts($d) { if ($d -and $d -is [datetime] -and $d.Year -gt 2000) { [int64](($d.ToUniversalTime() - [datetime]'1970-01-01').TotalSeconds) } else { 0 } }
function Bytes($q) { try { if ($q) { [double]$q.ToBytes() } else { $null } } catch { try { [double]($q.ToString() -replace '.*\(([\d,]+) bytes\).*', '$1' -replace ',', '') } catch { $null } } }
$ok = @{}
function Section([string]$name, [scriptblock]$code) {
    try { & $code; $ok[$name] = 1 } catch { $ok[$name] = 0; Write-Warning "$name : $($_.Exception.Message)" }
}

$up = 1
try { Add-PSSnapin Microsoft.Exchange.Management.PowerShell.SnapIn -ErrorAction Stop } catch {
    if (-not (Get-Command Get-MailboxDatabase -ErrorAction SilentlyContinue)) { $up = 0; Write-Warning "Exchange snap-in not available: $($_.Exception.Message)" }
}

if ($up) {
    Section 'version' {
        $s = Get-ExchangeServer -Identity $me
        $build = try { (Get-Command ExSetup.exe -ErrorAction Stop).FileVersionInfo.ProductVersion } catch {
            if ("$($s.AdminDisplayVersion)" -match '(\d+\.\d+) \(Build (\d+)\.(\d+)\)') { "$($Matches[1]).$($Matches[2]).$($Matches[3])" } else { '0.0.0.0' } }
        $b = [version]($build -replace '[^\d.]', '')
        # 15.1 = Exchange 2016, 15.2 below build 2562 = Exchange 2019 (both out of support since 14 Oct 2025), 15.2.2562+ = Subscription Edition
        $product = if ($b.Major -eq 15 -and $b.Minor -eq 1) { '2016' } elseif ($b.Major -eq 15 -and $b.Minor -eq 2 -and $b.Build -lt 2562) { '2019' } elseif ($b.Major -eq 15 -and $b.Minor -eq 2) { 'SE' } else { 'other' }
        M 'version_info' @{ server = $me; product = $product; build = $build; edition = "$($s.Edition)"; roles = "$($s.ServerRole)" } 1
        M 'supported' @{ server = $me; product = $product } $(if ($product -eq 'SE') { 1 } else { 0 })
    }
    Section 'components' {
        foreach ($c in Get-ServerComponentState -Identity $me) {
            M 'component_active' @{ server = $me; component = "$($c.Component)" } $(if ("$($c.State)" -eq 'Active') { 1 } else { 0 })
        }
    }
    Section 'databases' {
        $mbx = @{}
        try { Get-Mailbox -ResultSize Unlimited -WarningAction SilentlyContinue | Group-Object { "$($_.Database)" } | ForEach-Object { $mbx[$_.Name] = $_.Count } } catch { }
        foreach ($d in Get-MailboxDatabase -Server $me -Status) {
            if ("$($d.Server)" -ne $me) { continue }            # report each database once, from the server it is mounted on
            $DL = @{ server = $me; database = "$($d.Name)"; edb_drive = ("$($d.EdbFilePath)").Substring(0, 2); log_drive = ("$($d.LogFolderPath)").Substring(0, 2) }
            M 'db_mounted' $DL $(if ($d.Mounted) { 1 } else { 0 })
            M 'db_size_bytes' @{ server = $me; database = "$($d.Name)" } (Bytes $d.DatabaseSize)
            M 'db_whitespace_bytes' @{ server = $me; database = "$($d.Name)" } (Bytes $d.AvailableNewMailboxSpace)
            M 'db_mailboxes' @{ server = $me; database = "$($d.Name)" } $(if ($mbx.ContainsKey("$($d.Name)")) { $mbx["$($d.Name)"] } else { 0 })
            M 'db_last_full_backup_timestamp' @{ server = $me; database = "$($d.Name)" } (Ts $d.LastFullBackup)
            M 'db_last_incremental_backup_timestamp' @{ server = $me; database = "$($d.Name)" } (Ts $d.LastIncrementalBackup)
            M 'db_circular_logging' @{ server = $me; database = "$($d.Name)" } $(if ($d.CircularLoggingEnabled) { 1 } else { 0 })
        }
    }
    Section 'copies' {
        foreach ($c in Get-MailboxDatabaseCopyStatus -Server $me) {
            $CL = @{ server = $me; database = "$($c.DatabaseName)" }
            M 'db_copy_status' ($CL + @{ status = "$($c.Status)"; active = "$($c.ActiveCopy)" }) 1
            M 'db_copy_healthy' $CL $(if ("$($c.Status)" -in 'Mounted', 'Healthy') { 1 } else { 0 })
            M 'db_copy_queue' $CL $c.CopyQueueLength
            M 'db_replay_queue' $CL $c.ReplayQueueLength
            M 'db_content_index_healthy' ($CL + @{ state = "$($c.ContentIndexState)" }) $(if ("$($c.ContentIndexState)" -in 'Healthy', 'NotApplicable', '') { 1 } else { 0 })
        }
    }
    Section 'queues' {
        foreach ($q in Get-Queue -Server $me) {
            $err = "$($q.LastError)"; if ($err.Length -gt 120) { $err = $err.Substring(0, 120) }
            M 'queue_messages' @{ server = $me; queue = "$($q.Identity)"; type = "$($q.DeliveryType)"; status = "$($q.Status)"; next_hop = "$($q.NextHopDomain)"; last_error = $err } $q.MessageCount
        }
    }
    Section 'mailflow' {
        $since = (Get-Date).AddMinutes(-15)
        $events = @(Get-MessageTrackingLog -Server $me -Start $since -ResultSize Unlimited -ErrorAction Stop)
        foreach ($e in 'RECEIVE', 'SEND', 'DELIVER', 'FAIL', 'DSN', 'DEFER') {
            M 'messages_15m' @{ server = $me; event = $e } @($events | Where-Object { $_.EventId -eq $e }).Count
        }
        M 'messages_external_out_15m' @{ server = $me } @($events | Where-Object { $_.EventId -eq 'SEND' -and $_.Source -eq 'SMTP' }).Count
        M 'messages_external_in_15m' @{ server = $me } @($events | Where-Object { $_.EventId -eq 'RECEIVE' -and $_.Source -eq 'SMTP' -and $_.ClientIp -notlike '10.*' -and $_.ClientIp -notlike '192.168.*' }).Count
    }
    Section 'certificates' {
        foreach ($c in Get-ExchangeCertificate -Server $me) {
            $tp = "$($c.Thumbprint)"; $tp = $tp.Substring([Math]::Max(0, $tp.Length - 8))
            M 'cert_expiry_timestamp' @{ server = $me; subject = ("$($c.Subject)" -replace '^CN=', '' -replace ',.*', ''); services = "$($c.Services)"; self_signed = "$($c.IsSelfSigned)"; thumbprint = $tp } (Ts $c.NotAfter)
        }
    }
    Section 'health' {
        foreach ($h in Get-HealthReport -Identity $me | Where-Object { "$($_.AlertValue)" -ne 'Disabled' }) {
            $v = switch ("$($h.AlertValue)") { 'Healthy' { 1 } 'Degraded' { 0.5 } 'Repairing' { 0.5 } 'Unhealthy' { 0 } default { $null } }
            M 'health' @{ server = $me; healthset = "$($h.HealthSet)"; group = "$($h.HealthGroup)"; state = "$($h.AlertValue)" } $v
        }
    }
}
foreach ($k in $ok.Keys) { M 'section_ok' @{ server = $me; section = $k } $ok[$k] }
M 'up' @{ server = $me } $up
M 'collector_duration_seconds' @{ server = $me } ([math]::Round(((Get-Date) - $start).TotalSeconds, 1))
M 'last_run_timestamp' @{ server = $me } (Ts (Get-Date))

$text = ($L -join "`n") + "`n"
if ($Print) { $text; exit }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$tmp = Join-Path $OutDir 'cabi_exchange.prom.tmp'
[System.IO.File]::WriteAllText($tmp, $text, [System.Text.UTF8Encoding]::new($false))      # no BOM - the textfile collector rejects it
Move-Item -Force $tmp (Join-Path $OutDir 'cabi_exchange.prom')

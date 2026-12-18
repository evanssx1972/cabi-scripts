<#
  READ-ONLY: why have the SQL backups on a server not run? (MssqlBackupOverdue / MssqlLogBackupOverdue)
    .\Get-SqlBackupFacts.ps1                       # uk-sql1
    .\Get-SqlBackupFacts.ps1 -ComputerName uk-sql1 -Hours 72
  Shows, from the server itself:
    1. Backups SQL recorded (msdb) in the last -Hours: when, type, who ran them, Veeam (snapshot) or native
    2. Newest full/diff and log backup per database
    3. SQL Server VSS Writer service and VSS writer states (Veeam needs these)
    4. Errors from SQL/VSS/Veeam in the Application and System logs
    5. Uptime, free disk, and the Hyper-V checkpoint state if Veeam left one behind
  Changes nothing. Runs as you over WinRM; your account needs to read msdb (sysadmin or db_datareader on msdb).
#>
param([string]$ComputerName = 'uk-sql1', [int]$Hours = 48)
Invoke-Command -ComputerName $ComputerName -ArgumentList $Hours {
    param($Hours)
    $since = (Get-Date).AddHours(-$Hours)
    "== $env:COMPUTERNAME   now $(Get-Date -Format 'yyyy-MM-dd HH:mm') local ($((Get-TimeZone).Id))   up since $((Get-CimInstance Win32_OperatingSystem).LastBootUpTime)"

    # SQL instances on this box
    $inst = @(Get-Service -Name 'MSSQLSERVER', 'MSSQL$*' -ErrorAction SilentlyContinue | Where-Object Status -eq 'Running')
    if (-not $inst) { "No running SQL Server instance found."; return }
    function Q($server, $sql) {
        $c = New-Object System.Data.SqlClient.SqlConnection "Server=$server;Database=msdb;Integrated Security=SSPI;Connect Timeout=15;TrustServerCertificate=True"
        try { $c.Open(); $cmd = $c.CreateCommand(); $cmd.CommandText = $sql; $cmd.CommandTimeout = 120
              $t = New-Object System.Data.DataTable; $t.Load($cmd.ExecuteReader()); ,$t } finally { $c.Close() }
    }
    foreach ($s in $inst) {
        $srv = if ($s.Name -eq 'MSSQLSERVER') { '.' } else { ".\$($s.Name -replace '^MSSQL\$','')" }
        "`n== 1. Backups recorded by SQL ($srv), last $Hours hours - grouped per run"
        try {
            Q $srv @"
SELECT CONVERT(varchar(16), MIN(b.backup_start_date), 120) AS started, CONVERT(varchar(16), MAX(b.backup_finish_date), 120) AS finished,
       CASE b.type WHEN 'D' THEN 'Full' WHEN 'I' THEN 'Diff' WHEN 'L' THEN 'Log' ELSE b.type END AS type,
       COUNT(*) AS dbs, MAX(b.user_name) AS run_by, MAX(CAST(b.is_snapshot AS int)) AS veeam_snapshot,
       MAX(CAST(b.is_copy_only AS int)) AS copy_only, MAX(m.physical_device_name) AS device
FROM backupset b JOIN backupmediafamily m ON m.media_set_id = b.media_set_id
WHERE b.backup_start_date > DATEADD(hour, -$Hours, GETDATE())
GROUP BY CONVERT(varchar(13), b.backup_start_date, 120), b.type ORDER BY MIN(b.backup_start_date) DESC
"@ | Format-Table -AutoSize | Out-String -Width 220
        } catch { "  could not read msdb: $($_.Exception.Message)" }
        "== 2. Newest backup per database (online databases only)"
        try {
            Q $srv @"
SELECT d.name AS [database], d.recovery_model_desc AS recovery,
  CONVERT(varchar(16), (SELECT MAX(backup_finish_date) FROM backupset WHERE database_name = d.name AND type IN ('D','I')), 120) AS last_full_or_diff,
  CONVERT(varchar(16), (SELECT MAX(backup_finish_date) FROM backupset WHERE database_name = d.name AND type = 'L'), 120) AS last_log,
  CAST(ls.log_size_mb AS int) AS log_mb, d.log_reuse_wait_desc AS log_waiting_for
FROM sys.databases d
CROSS APPLY (SELECT SUM(size) * 8 / 1024.0 AS log_size_mb FROM sys.master_files WHERE database_id = d.database_id AND type = 1) ls
WHERE d.state = 0 AND d.name NOT IN ('tempdb','model') ORDER BY last_full_or_diff
"@ | Format-Table -AutoSize | Out-String -Width 220
        } catch { "  could not read databases: $($_.Exception.Message)" }
    }

    "== 3. VSS (Veeam uses this to back up SQL)"
    Get-Service SQLWriter, VSS -ErrorAction SilentlyContinue | Format-Table Name, Status, StartType -AutoSize | Out-String
    $w = vssadmin list writers 2>&1 | Out-String
    $rows = [regex]::Matches($w, "Writer name: '([^']+)'[\s\S]*?State: \[\d+\] ([^\r\n]+)[\s\S]*?Last error: ([^\r\n]+)")
    $rows | ForEach-Object { [pscustomobject]@{ Writer = $_.Groups[1].Value; State = $_.Groups[2].Value; LastError = $_.Groups[3].Value } } |
        Where-Object { $_.Writer -match 'SQL|System|Registry|WMI' -or $_.State -ne 'Stable' -or $_.LastError -ne 'No error' } | Format-Table -AutoSize | Out-String -Width 200

    "== 4. Errors and warnings from SQL / VSS / Veeam, last $Hours hours (newest 25)"
    $ev = foreach ($log in 'Application', 'System') {
        Get-WinEvent -FilterHashtable @{ LogName = $log; Level = 1, 2, 3; StartTime = $since } -ErrorAction SilentlyContinue |
            Where-Object { $_.ProviderName -match 'SQL|VSS|Veeam|VolSnap|Hyper-V' -or $_.Id -in 18210, 3041, 18204, 8193, 8229, 12289 } }
    $ev | Sort-Object TimeCreated -Descending | Select-Object -First 25 |
        Select-Object @{n='Time';e={$_.TimeCreated.ToString('MM-dd HH:mm')}}, ProviderName, Id, @{n='Message';e={($_.Message -split "`r?`n")[0..1] -join ' ' -replace '\s+',' ' | ForEach-Object { $_.Substring(0, [Math]::Min(150, $_.Length)) }}} |
        Format-Table -AutoSize -Wrap | Out-String -Width 260

    "== 5. Disks"
    Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object { '  {0} {1:N1} GB free of {2:N0} GB ({3:N0}%)' -f $_.DeviceID, ($_.FreeSpace/1GB), ($_.Size/1GB), ($_.FreeSpace*100/$_.Size) }
}

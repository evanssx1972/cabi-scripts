<#
.SYNOPSIS
  Pre-flight check for the SQL Server Grafana POC: runs every collector query (collectors\*.collector.yml) and the
  dashboard's Live queries against one instance and reports OK / rows / error for each. Read-only.
.EXAMPLE
  .\Test-SqlPoc.ps1 -SqlInstance UK-SQL1                       # as you (Windows login) - checks the queries work on this version
  .\Test-SqlPoc.ps1 -SqlInstance UK-SQL1 -SqlLogin cabi_monitor # as the monitoring login - checks its GRANTs are enough
  .\Test-SqlPoc.ps1 -SqlInstance 'UK-SQL1\INST01'              # named instance
  Also prints what to put in sql-servers.txt (FQDN, port, instance) and whether the server allows SQL logins.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SqlInstance,
    [string]$SqlLogin,                                        # omit = Windows authentication as you
    [string]$CollectorDir = (Join-Path $PSScriptRoot 'collectors'),
    [switch]$ShowRows                                         # print the first rows each query returns
)
$ErrorActionPreference = 'Stop'

# ---- connection
$cs = "Server=$SqlInstance;Database=master;Application Name=cabi-sql-poc-test;Connect Timeout=15;Encrypt=True;TrustServerCertificate=True"
if ($SqlLogin) {
    $sec = Read-Host "Password for $SqlLogin" -AsSecureString
    $pw = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
    $cs += ";User ID=$SqlLogin;Password=$pw"
} else { $cs += ";Integrated Security=SSPI" }
$conn = New-Object System.Data.SqlClient.SqlConnection $cs
try { $conn.Open() } catch { Write-Host "CANNOT CONNECT to $SqlInstance : $($_.Exception.InnerException.Message) $($_.Exception.Message)" -ForegroundColor Red
    Write-Host "Check: name/instance, TCP 1433 (or the instance port) open from this PC, SQL Browser (UDP 1434) for a named instance."; exit 1 }

function Invoke-Q([string]$sql) {
    $cmd = $conn.CreateCommand(); $cmd.CommandText = $sql; $cmd.CommandTimeout = 30
    $da = New-Object System.Data.SqlClient.SqlDataAdapter $cmd; $t = New-Object System.Data.DataTable
    $sw = [Diagnostics.Stopwatch]::StartNew(); [void]$da.Fill($t); $sw.Stop()
    return @{ Table = $t; Ms = $sw.ElapsedMilliseconds }
}

# ---- facts about the instance (for sql-servers.txt and the DBAs)
$facts = (Invoke-Q @"
SELECT CAST(SERVERPROPERTY('MachineName') AS nvarchar(128)) AS machine,
       ISNULL(CAST(SERVERPROPERTY('InstanceName') AS nvarchar(128)), 'MSSQLSERVER') AS instance_name,
       CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(32)) AS version,
       CAST(SERVERPROPERTY('Edition') AS nvarchar(128)) AS edition,
       CAST(ISNULL(SERVERPROPERTY('ProductUpdateLevel'), SERVERPROPERTY('ProductLevel')) AS nvarchar(32)) AS update_level,
       CASE CAST(SERVERPROPERTY('IsIntegratedSecurityOnly') AS int) WHEN 1 THEN 'Windows only - use an AD account (see 01-create-monitoring-login.sql)' ELSE 'Mixed (SQL logins allowed)' END AS auth_mode,
       CAST(SERVERPROPERTY('IsHadrEnabled') AS int) AS hadr,
       (SELECT local_tcp_port FROM sys.dm_exec_connections WHERE session_id = @@SPID) AS tcp_port,
       (SELECT COUNT(*) FROM sys.databases) AS databases,
       SUSER_SNAME() AS connected_as,
       IS_SRVROLEMEMBER('sysadmin') AS is_sysadmin
"@).Table.Rows[0]
$fqdn = try { [Net.Dns]::GetHostEntry(($SqlInstance -split '\\')[0]).HostName } catch { ($SqlInstance -split '\\')[0] }
Write-Host ""
Write-Host "== $SqlInstance" -ForegroundColor Cyan
"  Machine / instance : {0} / {1}  (port {2})" -f $facts.machine, $facts.instance_name, $facts.tcp_port
"  Version            : {0} {1} - {2}" -f $facts.version, $facts.update_level, $facts.edition
"  Authentication     : {0}" -f $facts.auth_mode
"  Databases          : {0}   Always On enabled: {1}" -f $facts.databases, $facts.hadr
"  Connected as       : {0}   sysadmin: {1}" -f $facts.connected_as, $facts.is_sysadmin
if (-not $SqlLogin -and $facts.is_sysadmin -eq 1) {
    Write-Host "  (You are sysadmin, so this proves the queries work on this version - re-run with -SqlLogin cabi_monitor to prove the GRANTs.)" -ForegroundColor DarkGray }
$addr = if ($facts.instance_name -ne 'MSSQLSERVER') { "$fqdn\$($facts.instance_name)" } elseif ($facts.tcp_port -isnot [DBNull] -and $facts.tcp_port -ne 1433) { "${fqdn}:$($facts.tcp_port)" } else { $fqdn }
$name = ($facts.machine + $(if ($facts.instance_name -ne 'MSSQLSERVER') { '-' + $facts.instance_name } else { '' })).ToLower()
Write-Host "  sql-servers.txt    : $name   $addr   prod   $($facts.machine.ToLower())" -ForegroundColor Green

# ---- collector queries (parsed from the YAML files: every 'query: |' block)
$tests = [System.Collections.Generic.List[object]]::new()
foreach ($f in Get-ChildItem $CollectorDir -Filter '*.collector.yml' | Sort-Object Name) {
    $lines = Get-Content $f.FullName; $current = $null; $i = 0
    while ($i -lt $lines.Count) {
        $l = $lines[$i]
        if ($l -match '^\s*-\s*(metric_name|query_name):\s*(\S+)') { $current = $Matches[2] }
        if ($l -match '^(\s*)query:\s*\|\s*$') {
            $ind = $Matches[1].Length; $body = @(); $i++
            while ($i -lt $lines.Count -and ($lines[$i] -eq '' -or ($lines[$i] -match '^(\s*)' -and $Matches[1].Length -gt $ind))) { $body += $lines[$i]; $i++ }
            $tests.Add([pscustomobject]@{ Source = ($f.BaseName -replace '\.collector$', ''); Name = $current; Sql = ($body -join "`n") }); continue
        }
        $i++
    }
}

# ---- the dashboard's Live queries (same text as build_sql_dashboard.py, cut down to TOP 5)
$live = [ordered]@{
  'running-now'      = "SELECT TOP 5 r.session_id, r.status, r.command, r.wait_type, DATEDIFF(second, r.start_time, GETDATE()) AS elapsed_s, s.program_name, LEFT(t.text, 100) AS stmt FROM sys.dm_exec_requests r JOIN sys.dm_exec_sessions s ON s.session_id = r.session_id OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t WHERE s.is_user_process = 1 AND r.session_id <> @@SPID"
  'head-blockers'    = "SELECT s.session_id, s.login_name, s.open_transaction_count FROM sys.dm_exec_sessions s LEFT JOIN sys.dm_exec_connections c ON c.session_id = s.session_id OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) t WHERE s.session_id IN (SELECT blocking_session_id FROM sys.dm_exec_requests WHERE blocking_session_id > 0)"
  'top-queries'      = "SELECT TOP 5 ISNULL(DB_NAME(t.dbid), '(ad hoc)') AS db, qs.execution_count, qs.total_worker_time / 1000000.0 AS cpu_s, LEFT(t.text, 80) AS stmt FROM sys.dm_exec_query_stats qs CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) t ORDER BY qs.total_worker_time DESC"
  'missing-indexes'  = "SELECT TOP 5 DB_NAME(d.database_id) AS db, d.statement, s.avg_user_impact FROM sys.dm_db_missing_index_group_stats s JOIN sys.dm_db_missing_index_groups g ON g.index_group_handle = s.group_handle JOIN sys.dm_db_missing_index_details d ON d.index_handle = g.index_handle"
  'job-failures-7d'  = "SELECT TOP 5 j.name, h.step_name, h.run_date, LEFT(h.message, 100) AS msg FROM msdb.dbo.sysjobhistory h JOIN msdb.dbo.sysjobs j ON j.job_id = h.job_id WHERE h.run_status = 0 AND h.step_id > 0 AND h.run_date >= CONVERT(int, CONVERT(char(8), DATEADD(day, -7, GETDATE()), 112))"
}
foreach ($k in $live.Keys) { $tests.Add([pscustomobject]@{ Source = 'live'; Name = $k; Sql = $live[$k] }) }

# ---- run them
$results = foreach ($t in $tests) {
    try {
        $r = Invoke-Q $t.Sql
        if ($ShowRows -and $r.Table.Rows.Count) { Write-Host "-- $($t.Source)/$($t.Name)" -ForegroundColor DarkCyan; $r.Table | Select-Object -First 5 | Format-Table -AutoSize | Out-String -Width 220 | Write-Host }
        [pscustomobject]@{ Collector = $t.Source; Query = $t.Name; Result = 'OK'; Rows = $r.Table.Rows.Count; Ms = $r.Ms; Error = '' }
    } catch {
        $m = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
        [pscustomobject]@{ Collector = $t.Source; Query = $t.Name; Result = 'FAILED'; Rows = ''; Ms = ''; Error = ($m -replace '\s+', ' ') }
    }
}
$conn.Close()
Write-Host ""
$results | Format-Table Collector, Query, Result, Rows, Ms, Error -AutoSize | Out-String -Width 250 | Write-Host
$bad = @($results | Where-Object Result -eq 'FAILED')
$out = Join-Path $PSScriptRoot ("sql-poc-test-{0}-{1:yyyyMMdd-HHmm}.csv" -f (($SqlInstance -replace '[\\:]', '_')), (Get-Date))
$results | Export-Csv $out -NoTypeInformation
if ($bad.Count) {
    Write-Host "$($bad.Count) query(s) FAILED - send me $out." -ForegroundColor Red
    Write-Host "  'permission denied' / 'not able to access msdb' = a GRANT missing for this login; 'Invalid object name' = feature/version not present."
} else {
    Write-Host "All $($results.Count) queries OK. Notes: 0 rows is normal for ha-dr (no Always On), head-blockers (no blocking), job-failures-7d (no failures)." -ForegroundColor Green
}
Write-Host "Saved: $out"
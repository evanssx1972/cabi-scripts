<#
.SYNOPSIS
  Puts a realistic, time-limited load on the cabi_loadtest database so the Grafana SQL Server dashboard has something
  to show: batch requests, CPU, compilations, reads, log writes, lock waits - and optionally blocking and deadlocks.
  Only touches cabi_loadtest (create it first with 02-loadtest-setup.sql). Stops by itself after -Minutes.
.EXAMPLE
  .\Start-SqlLoad.ps1 -SqlInstance UK-SQL1                         # 8 sessions, 15 minutes, moderate load
  .\Start-SqlLoad.ps1 -SqlInstance UK-SQL1 -Workers 12 -Minutes 20 -Intensity High
  .\Start-SqlLoad.ps1 -SqlInstance UK-SQL1 -Blocking               # + one session blocks another for 6 minutes (fires MssqlBlocking)
  .\Start-SqlLoad.ps1 -SqlInstance UK-SQL1 -Deadlocks              # + 8 deliberate deadlocks (Deadlocks tile / alert)
  Stop early: Ctrl+C, then  Get-Job sqlload* | Stop-Job; Get-Job sqlload* | Remove-Job   (or run 03-loadtest-cleanup.sql).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$SqlInstance,
    [int]$Workers = 8,
    [int]$Minutes = 15,
    [ValidateSet('Low', 'Medium', 'High')][string]$Intensity = 'Medium',
    [switch]$Blocking,
    [switch]$Deadlocks
)
$ErrorActionPreference = 'Stop'
$cs = "Server=$SqlInstance;Database=cabi_loadtest;Integrated Security=SSPI;Application Name=cabi-loadtest;Connect Timeout=15;Encrypt=True;TrustServerCertificate=True"
$pause = @{ Low = 200; Medium = 40; High = 0 }[$Intensity]          # ms between statements per session
$end = (Get-Date).AddMinutes($Minutes)

# quick check the database is there
$c = New-Object System.Data.SqlClient.SqlConnection $cs
try { $c.Open(); $cmd = $c.CreateCommand(); $cmd.CommandText = 'SELECT COUNT(*) FROM dbo.Orders'; $rows = $cmd.ExecuteScalar(); $c.Close() }
catch { Write-Host "Cannot use cabi_loadtest on ${SqlInstance}: $($_.Exception.Message)" -ForegroundColor Red; Write-Host 'Run 02-loadtest-setup.sql first.'; exit 1 }
Write-Host "cabi_loadtest on $SqlInstance has $rows orders. Starting $Workers sessions ($Intensity) until $($end.ToString('HH:mm'))..." -ForegroundColor Cyan

# ---- the mixed workload one session runs
$worker = {
    param($cs, $end, $pause, $n)
    $conn = New-Object System.Data.SqlClient.SqlConnection $cs; $conn.Open()
    $rnd = New-Object System.Random ($n * 7919)
    $count = @{ lookup = 0; adhoc = 0; report = 0; write = 0; errors = 0 }
    while ((Get-Date) -lt $end) {
        $cmd = $conn.CreateCommand(); $cmd.CommandTimeout = 120
        $roll = $rnd.Next(100)
        try {
            if ($roll -lt 60) {
                # 60%: point lookup by primary key, parameterised (lots of cheap batch requests)
                $cmd.CommandText = 'SELECT OrderId, CustomerId, Amount, Status FROM dbo.Orders WHERE OrderId = @id'
                [void]$cmd.Parameters.AddWithValue('@id', $rnd.Next(1, 1000000)); [void]$cmd.ExecuteScalar(); $count.lookup++
            } elseif ($roll -lt 75) {
                # 15%: ad hoc query with literals (new plan each time = compilations) on an unindexed column (table scan = reads, CPU)
                $cmd.CommandText = "SELECT COUNT(*), SUM(Amount) FROM dbo.Orders WHERE CustomerId = $($rnd.Next(50000)) AND Amount > $($rnd.Next(900))"
                [void]$cmd.ExecuteScalar(); $count.adhoc++
            } elseif ($roll -lt 80) {
                # 5%: reporting query - aggregate, sort, parallelism, tempdb
                $cmd.CommandText = 'SELECT TOP (20) CustomerId, COUNT(*) AS orders, SUM(Amount) AS total FROM dbo.Orders GROUP BY CustomerId ORDER BY total DESC'
                $r = $cmd.ExecuteReader(); while ($r.Read()) { }; $r.Close(); $count.report++
            } else {
                # 20%: writes - inserts, updates, deletes (log writes, locks)
                $cmd.CommandText = @"
INSERT dbo.Orders (CustomerId, OrderDate, Amount, Status, Notes)
SELECT TOP (200) ABS(CHECKSUM(NEWID())) % 50000, SYSDATETIME(), (ABS(CHECKSUM(NEWID())) % 100000) / 100.0, 0, 'load test insert' FROM sys.all_objects;
UPDATE TOP (100) dbo.Orders SET Status = (Status + 1) % 5 WHERE OrderId BETWEEN @a AND @a + 5000;
DELETE TOP (50) FROM dbo.Orders WHERE OrderId > 1000000 AND OrderId % 7 = @m;
"@
                [void]$cmd.Parameters.AddWithValue('@a', $rnd.Next(1, 995000)); [void]$cmd.Parameters.AddWithValue('@m', $rnd.Next(7))
                [void]$cmd.ExecuteNonQuery(); $count.write++
            }
        } catch { $count.errors++ }
        if ($pause) { Start-Sleep -Milliseconds ($rnd.Next($pause) + [int]($pause / 2)) }
    }
    $conn.Close()
    [pscustomobject]@{ Session = $n; Lookups = $count.lookup; AdHoc = $count.adhoc; Reports = $count.report; Writes = $count.write; Errors = $count.errors }
}

$jobs = @()
1..$Workers | ForEach-Object { $jobs += Start-Job -Name "sqlload-$_" -ScriptBlock $worker -ArgumentList $cs, $end, $pause, $_ }

# ---- optional: one session holds a lock for 6 minutes, another waits on it (Live > Blocking, MssqlBlocking alert after 5 min)
if ($Blocking) {
    $holdFor = [Math]::Min(6, $Minutes)
    $jobs += Start-Job -Name 'sqlload-blocker' -ArgumentList $cs, $holdFor -ScriptBlock {
        param($cs, $mins)
        $c = New-Object System.Data.SqlClient.SqlConnection $cs; $c.Open(); $k = $c.CreateCommand(); $k.CommandTimeout = 0
        $k.CommandText = "BEGIN TRAN; UPDATE dbo.BlockDemo SET Val = Val + 1 WHERE Id = 1; WAITFOR DELAY '00:0$($mins):00'; ROLLBACK;"
        [void]$k.ExecuteNonQuery(); $c.Close(); [pscustomobject]@{ Session = 'blocker'; Note = "held BlockDemo row 1 for $mins min" }
    }
    Start-Sleep -Seconds 3
    $jobs += Start-Job -Name 'sqlload-blocked' -ArgumentList $cs -ScriptBlock {
        param($cs)
        $c = New-Object System.Data.SqlClient.SqlConnection $cs; $c.Open(); $k = $c.CreateCommand(); $k.CommandTimeout = 0
        $k.CommandText = 'UPDATE dbo.BlockDemo SET Val = Val + 1 WHERE Id = 1;'
        $t = [Diagnostics.Stopwatch]::StartNew(); [void]$k.ExecuteNonQuery(); $c.Close()
        [pscustomobject]@{ Session = 'blocked'; Note = "waited $([int]$t.Elapsed.TotalSeconds) s" }
    }
    Write-Host "Blocking started: session 'blocker' holds a row lock for $holdFor min. Watch Live > Blocking now; the MssqlBlocking alert fires after about 5 minutes." -ForegroundColor Yellow
}

# ---- optional: two sessions update two rows in opposite order -> SQL Server picks a deadlock victim each round
if ($Deadlocks) {
    $dl = {
        param($cs, $first, $second)
        $won = 0; $victim = 0
        1..8 | ForEach-Object {
            $c = New-Object System.Data.SqlClient.SqlConnection $cs; $c.Open(); $k = $c.CreateCommand(); $k.CommandTimeout = 60
            $k.CommandText = "BEGIN TRAN; UPDATE dbo.BlockDemo SET Val = Val + 1 WHERE Id = $first; WAITFOR DELAY '00:00:03'; UPDATE dbo.BlockDemo SET Val = Val + 1 WHERE Id = $second; COMMIT;"
            try { [void]$k.ExecuteNonQuery(); $won++ } catch { if ($_.Exception.Message -match 'deadlock') { $victim++ } }
            $c.Close(); Start-Sleep -Seconds 5
        }
        [pscustomobject]@{ Session = "deadlock $first-$second"; Note = "completed $won, deadlock victim $victim" }
    }
    $jobs += Start-Job -Name 'sqlload-deadlock-a' -ScriptBlock $dl -ArgumentList $cs, 2, 3
    $jobs += Start-Job -Name 'sqlload-deadlock-b' -ScriptBlock $dl -ArgumentList $cs, 3, 2
    Write-Host 'Deadlocks started: 8 rounds over about 1.5 minutes. The Deadlocks (24 h) tile counts them.' -ForegroundColor Yellow
}

# ---- wait, with a progress line
try {
    while ((Get-Date) -lt $end.AddSeconds(30) -and ($jobs | Where-Object State -eq 'Running')) {
        $left = [int]($end - (Get-Date)).TotalMinutes
        Write-Progress -Activity "Load on $SqlInstance (cabi_loadtest)" -Status "$(@($jobs | Where-Object State -eq 'Running').Count) sessions running, about $left min left - watch https://internal-grafana.cabi.org/d/cabi-sqlserver"
        Start-Sleep -Seconds 10
    }
} finally {
    Write-Progress -Activity 'Load' -Completed
    $res = $jobs | Wait-Job -Timeout 150 | Receive-Job -ErrorAction SilentlyContinue
    $jobs | Remove-Job -Force -ErrorAction SilentlyContinue
    $res | Where-Object { $_.PSObject.Properties.Name -contains 'Lookups' } | Select-Object Session, Lookups, AdHoc, Reports, Writes, Errors | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
    $res | Where-Object { $_.PSObject.Properties.Name -contains 'Note' } | Select-Object Session, Note | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
    Write-Host 'Load finished. Remove the test database when the demo is over: 03-loadtest-cleanup.sql' -ForegroundColor Green
}

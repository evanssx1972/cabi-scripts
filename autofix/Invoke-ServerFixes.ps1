<#
.SYNOPSIS
  Server compliance auto-fixes, driven by the Server Estate worklist in Grafana:
    1. Monitoring  - deploys windows_exporter to Windows servers flagged "not monitored" (Deploy-WindowsExporter.ps1),
                     then applies the updated Prometheus target list (windows-targets.yaml) with kubectl.
    2. Nessus      - launches a catch-up Nessus scan against servers "not scanned by Nessus in 30 days".
  Results go to D:\ScriptOutput and to the NOC dashboard (Pushgateway job "server_autofix").

.DESCRIPTION
  Runs on HQ-AUTO1 (manually or from the Azure DevOps pipeline server-fixes.yml).
  DRY RUN BY DEFAULT - nothing is changed unless you add -Apply.

    .\Invoke-ServerFixes.ps1                         # dry run: list what would be fixed
    .\Invoke-ServerFixes.ps1 -Apply -MaxServers 5    # fix up to 5 servers per fix
    .\Invoke-ServerFixes.ps1 -Apply -Fix Monitoring  # only one fix

  Needs (environment variables, or a file of NAME=value lines passed with -EnvFile):
    GRAFANA_URL         https://internal-grafana.cabi.org
    GRAFANA_TOKEN       Grafana service-account token (Viewer is enough here)
    NESSUS_URL          https://tenable-nessus.cabi.org:8834
    NESSUS_ACCESS_KEY / NESSUS_SECRET_KEY
    NESSUS_CATCHUP_SCAN name of a Nessus scan to launch for the catch-up (create it once, e.g. "Servers - catch-up")
  Monitoring fix also needs: Deploy-WindowsExporter.ps1, cabi-windows-textfile.ps1 and the windows_exporter MSI in -DeployFolder,
  the ActiveDirectory module, WinRM admin on the servers, and kubectl with a kubeconfig for the on-prem cluster.
#>
[CmdletBinding()]
param(
    [switch]$Apply,
    [ValidateSet('All', 'Monitoring', 'Nessus')][string]$Fix = 'All',
    [int]$MaxServers = 10,                                        # per fix per run - limits the blast radius
    [string[]]$Exclude = @(),                                     # server names to never touch (wildcards)
    [string]$DeployFolder = $PSScriptRoot,                        # where Deploy-WindowsExporter.ps1 + MSI live
    [string]$EnvFile,
    [string]$OutDir = $(if (Test-Path 'D:\ScriptOutput') { 'D:\ScriptOutput\server-fixes' } else { Join-Path $PSScriptRoot 'output' }),
    [string]$PrometheusUid = 'PBFA97CFB590B2093',
    [switch]$SkipNoc
)
$ErrorActionPreference = 'Stop'
if ($EnvFile) {
    Get-Content $EnvFile | Where-Object { $_ -match '^\s*([A-Z_]+)\s*=\s*(.*)$' } | ForEach-Object {
        $k, $v = $_ -split '=', 2; [Environment]::SetEnvironmentVariable($k.Trim(), $v.Trim().Trim('"').Trim("'"))
    }
}
foreach ($v in 'GRAFANA_URL', 'GRAFANA_TOKEN') { if (-not [Environment]::GetEnvironmentVariable($v)) { throw "Set $v (environment variable or -EnvFile)" } }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$mode = if ($Apply) { 'APPLY' } else { 'DRY RUN' }
Write-Host "Server fixes - $mode - max $MaxServers per fix" -ForegroundColor Cyan

function Get-Worklist([string]$promql) {
    $u = "$($env:GRAFANA_URL.TrimEnd('/'))/api/datasources/proxy/uid/$PrometheusUid/api/v1/query?query=" + [uri]::EscapeDataString($promql)
    $r = Invoke-RestMethod -Uri $u -Headers @{ Authorization = "Bearer $env:GRAFANA_TOKEN" } -TimeoutSec 60
    if ($r.status -ne 'success') { throw "Prometheus query failed: $promql" }
    @($r.data.result | ForEach-Object { $_.metric })
}
function Test-Excluded($name) { [bool]($Exclude | Where-Object { $name -like $_ }) }

$results = [System.Collections.Generic.List[object]]::new()
function Add-Result($fix, $server, $result) { $results.Add([pscustomobject]@{ Fix = $fix; Server = $server; Result = $result; Time = Get-Date -Format s }) }

# ------------------------------------------------------------------ 1. monitoring
$monCount = 0
if ($Fix -in 'All', 'Monitoring') {
    $rows = Get-Worklist 'server_device_last_seen_timestamp{status="Active",agent_monitoring="missing"}'
    $todo = @($rows | Where-Object { $_.os -match '(?i)windows' -and $_.platform -notmatch '(?i)ESXi|Azure' -and -not (Test-Excluded $_.hostname) } |
              Sort-Object hostname -Unique | Select-Object -ExpandProperty hostname)
    $skipped = @($rows | Where-Object { $_.hostname -notin $todo } | Select-Object -ExpandProperty hostname)
    foreach ($s in $skipped) { Add-Result 'Monitoring' $s 'SKIPPED: not Windows / ESXi / Azure / excluded - add to WhatsUp Gold instead' }
    $batch = @($todo | Select-Object -First $MaxServers)
    foreach ($s in ($todo | Select-Object -Skip $MaxServers)) { Add-Result 'Monitoring' $s "QUEUED: over -MaxServers $MaxServers, next run" }
    Write-Host "Monitoring: $($todo.Count) Windows server(s) without monitoring; this run: $($batch.Count)" -ForegroundColor Yellow
    if ($batch.Count) {
        $deploy = Join-Path $DeployFolder 'Deploy-WindowsExporter.ps1'
        if (-not (Test-Path $deploy)) { throw "Deploy-WindowsExporter.ps1 not found in $DeployFolder (use -DeployFolder)" }
        if (-not $Apply) {
            foreach ($s in $batch) { Add-Result 'Monitoring' $s 'WOULD DEPLOY windows_exporter (dry run)' }
        } else {
            $out = & $deploy -ComputerName $batch 6>&1 4>&1 3>&1 2>&1
            $csv = Get-ChildItem $DeployFolder -Filter 'windows-exporter-deploy-*.csv' | Sort-Object LastWriteTime -Descending | Select-Object -First 1
            $dep = if ($csv -and $csv.LastWriteTime -gt (Get-Date).AddMinutes(-30)) { @(Import-Csv $csv.FullName) } else { @() }
            foreach ($s in $batch) {
                $r = $dep | Where-Object { $_.Server -eq $s } | Select-Object -First 1
                Add-Result 'Monitoring' $s $(if ($r) { $r.Result } else { 'FAILED: no result from Deploy-WindowsExporter.ps1 - see log' })
            }
            $out | Out-File (Join-Path $OutDir "deploy-windows-exporter-$stamp.log")
            $targets = Join-Path $DeployFolder 'windows-targets.yaml'
            if (($dep | Where-Object Result -like 'OK*') -and (Test-Path $targets)) {
                if (Get-Command kubectl -ErrorAction SilentlyContinue) {
                    $k = & kubectl apply -f $targets 2>&1
                    Add-Result 'Monitoring' '(Prometheus targets)' "kubectl apply: $($k -join ' ')"
                } else { Add-Result 'Monitoring' '(Prometheus targets)' "MANUAL: kubectl not found - copy $targets to the master and kubectl apply it" }
            }
        }
        $monCount = $batch.Count
    }
}

# ------------------------------------------------------------------ 2. Nessus catch-up
$nesCount = 0
if ($Fix -in 'All', 'Nessus') {
    $rows = Get-Worklist 'server_device_last_seen_timestamp{status="Active",actions=~".*Not scanned by Nessus.*"}'
    $todo = @($rows | Where-Object { -not (Test-Excluded $_.hostname) } | Sort-Object hostname -Unique | Select-Object -ExpandProperty hostname)
    Write-Host "Nessus: $($todo.Count) server(s) not scanned in 30 days" -ForegroundColor Yellow
    # resolve to an address Nessus can reach
    $targets = foreach ($s in ($todo | Select-Object -First ([Math]::Max($MaxServers * 5, 25)))) {   # scanning is read-only, so a bigger batch
        try { $a = Resolve-DnsName $s -Type A -ErrorAction Stop | Where-Object IPAddress | Select-Object -First 1
              [pscustomobject]@{ Server = $s; Target = if ($a.Name) { $a.Name } else { $s }; IP = $a.IPAddress } }
        catch { Add-Result 'Nessus' $s 'SKIPPED: name does not resolve in DNS' }
    }
    $targets = @($targets)
    $list = Join-Path $OutDir "nessus-catchup-targets-$stamp.txt"
    $targets.Target | Set-Content $list
    if ($targets.Count) {
        if (-not $Apply) {
            foreach ($t in $targets) { Add-Result 'Nessus' $t.Server "WOULD SCAN $($t.Target) ($($t.IP)) (dry run)" }
        } elseif (-not $env:NESSUS_URL -or -not $env:NESSUS_CATCHUP_SCAN) {
            foreach ($t in $targets) { Add-Result 'Nessus' $t.Server "MANUAL: set NESSUS_URL/keys/NESSUS_CATCHUP_SCAN, or paste $list into a scan" }
        } else {
            add-type -TypeDefinition 'public class CabiTrustAll : System.Net.ICertificatePolicy { public bool CheckValidationResult(System.Net.ServicePoint a, System.Security.Cryptography.X509Certificates.X509Certificate b, System.Net.WebRequest c, int d) { return true; } }' -ErrorAction SilentlyContinue
            [System.Net.ServicePointManager]::CertificatePolicy = New-Object CabiTrustAll        # Nessus uses a self-signed certificate
            [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
            $h = @{ 'X-ApiKeys' = "accessKey=$env:NESSUS_ACCESS_KEY; secretKey=$env:NESSUS_SECRET_KEY" }
            $base = $env:NESSUS_URL.TrimEnd('/')
            try {
                $scan = (Invoke-RestMethod "$base/scans" -Headers $h).scans | Where-Object name -eq $env:NESSUS_CATCHUP_SCAN | Select-Object -First 1
                if (-not $scan) { throw "scan '$($env:NESSUS_CATCHUP_SCAN)' not found - create it once in Nessus (any target, your server policy/credentials)" }
                if ($scan.status -in 'running', 'pending') { throw "scan '$($scan.name)' is already running - next run will try again" }
                $body = @{ alt_targets = @($targets.Target) } | ConvertTo-Json
                $r = Invoke-RestMethod "$base/scans/$($scan.id)/launch" -Method Post -Headers $h -ContentType 'application/json' -Body $body
                foreach ($t in $targets) { Add-Result 'Nessus' $t.Server "LAUNCHED in '$($scan.name)' (scan uuid $($r.scan_uuid))" }
            } catch {
                $msg = $_.Exception.Message
                if ($msg -match '403|404|not supported') { $msg += " - this Nessus edition may not allow launching scans by API: paste $list into the scan's Targets instead" }
                foreach ($t in $targets) { Add-Result 'Nessus' $t.Server "FAILED: $msg" }
            }
        }
        $nesCount = $targets.Count
    }
}

# ------------------------------------------------------------------ report + NOC
$results | Format-Table Fix, Server, Result -AutoSize -Wrap | Out-String -Width 220 | Write-Host
$report = Join-Path $OutDir "server-fixes-$stamp.csv"
$results | Export-Csv $report -NoTypeInformation
Write-Host "Report: $report" -ForegroundColor Cyan

if ($Apply -and -not $SkipNoc) {
    # push results for the NOC "Automation" tiles through a short kubectl port-forward to the Pushgateway
    $lines = @('# TYPE server_autofix_servers gauge')
    foreach ($f in 'Monitoring', 'Nessus') {
        $r = @($results | Where-Object { $_.Fix -eq $f -and $_.Server -notlike '(*' })
        foreach ($st in @{ ok = '^(OK|LAUNCHED)'; failed = '^FAILED'; manual = '^MANUAL'; queued = '^QUEUED'; skipped = '^SKIPPED' }.GetEnumerator()) {
            $lines += "server_autofix_servers{fix=`"$f`",result=`"$($st.Key)`"} $(@($r | Where-Object { $_.Result -match $st.Value }).Count)"
        }
    }
    $lines += "server_autofix_last_run_timestamp $([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
    $pf = $null
    try {
        $pf = Start-Process kubectl -ArgumentList 'port-forward', '-n', 'monitoring', 'svc/pushgateway', '19091:9091' -PassThru -WindowStyle Hidden
        Start-Sleep -Seconds 4
        Invoke-RestMethod -Uri 'http://127.0.0.1:19091/metrics/job/server_autofix' -Method Put -Body (($lines -join "`n") + "`n") -ContentType 'text/plain' | Out-Null
        Write-Host 'NOC updated (Pushgateway job server_autofix)' -ForegroundColor Green
    } catch { Write-Warning "Could not update the NOC tiles: $($_.Exception.Message)" }
    finally { if ($pf -and -not $pf.HasExited) { Stop-Process -Id $pf.Id -Force } }
}
if (@($results | Where-Object Result -like 'FAILED*').Count) { exit 1 }

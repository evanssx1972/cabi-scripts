<#
.SYNOPSIS
  Turns on windows_exporter's IIS collector on web servers so Grafana shows requests, errors, connections and
  app pool state per site / app pool. Run from your PC as an admin on the servers (PowerShell remoting).
  Backs up the service settings and puts them back if the exporter doesn't come up with IIS metrics.
.EXAMPLE
  .\Enable-IisMetrics.ps1                              # devweb05, devweb06
  .\Enable-IisMetrics.ps1 -ComputerName cabiweb1,cabiweb2
#>
[CmdletBinding()]
param([string[]]$ComputerName = @('devweb05', 'devweb06'))

Invoke-Command -ComputerName $ComputerName -ScriptBlock {
    $ErrorActionPreference = 'Stop'
    $name = $env:COMPUTERNAME
    if (-not (Get-Service W3SVC -ErrorAction SilentlyContinue)) { return "$name : IIS (W3SVC) not installed - skipped" }
    $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\windows_exporter'
    if (-not (Test-Path $key)) { return "$name : windows_exporter not installed - skipped" }
    $img = (Get-ItemProperty $key).ImagePath
    $cfgFile = if ($img -match '--config\.file[= ]"?([^"]+?\.ya?ml)"?(\s|$)') { $Matches[1] } else { $null }
    $stamp = Get-Date -Format yyyyMMdd-HHmmss
    $changed = $false

    # the collector list can be on the service command line (MSI install) or in config.yaml - command line wins if both
    if ($img -match '--collectors\.enabled[= ]"?([^" ]+)"?') {
        $list = $Matches[1]
        if ($list -notmatch '(^|,)iis(,|$)') {
            Set-Content "C:\ProgramData\CABI\windows_exporter\imagepath.bak-$stamp" $img -ErrorAction SilentlyContinue
            $new = $img -replace [regex]::Escape($Matches[0]), ($Matches[0] -replace [regex]::Escape($list), "$list,iis")
            Set-ItemProperty $key ImagePath $new; $changed = $true; $where = 'service command line'
        }
    } elseif ($cfgFile -and (Test-Path $cfgFile)) {
        $y = Get-Content $cfgFile -Raw
        Copy-Item $cfgFile "$cfgFile.bak-$stamp"
        if ($y -match '(?m)^(\s*enabled:\s*)["'']?([^"''\r\n]+)["'']?') {
            $list = $Matches[2].Trim()
            if ($list -notmatch '(^|,)iis(,|$)') { $y = $y -replace [regex]::Escape($Matches[0]), ($Matches[1] + "$list,iis"); $changed = $true }
        } else {
            # no list anywhere = the exporter's defaults are in use; write them out with iis added
            $line = "  enabled: cpu,logical_disk,memory,net,os,physical_disk,service,system,textfile,update,iis"
            if ($y -match '(?m)^collectors:\s*$') { $y = $y -replace '(?m)^collectors:\s*$', "collectors:`r`n$line" }
            else { $y = "collectors:`r`n$line`r`n" + $y }
            $changed = $true
        }
        if ($changed) { [System.IO.File]::WriteAllText($cfgFile, $y, [System.Text.UTF8Encoding]::new($false)); $where = $cfgFile }
    } else { return "$name : can't find the collector list (ImagePath: $img)" }

    if (-not $changed) { $state = 'IIS collector was already on' }
    else {
        Restart-Service windows_exporter -Force; Start-Sleep 15
        $m = try { (Invoke-WebRequest -UseBasicParsing 'http://localhost:9182/metrics' -TimeoutSec 60).Content } catch { '' }
        if ((Get-Service windows_exporter).Status -ne 'Running' -or $m -notmatch 'windows_iis_') {
            Set-ItemProperty $key ImagePath $img; if ($cfgFile -and (Test-Path "$cfgFile.bak-$stamp")) { Copy-Item "$cfgFile.bak-$stamp" $cfgFile -Force }
            Restart-Service windows_exporter -Force
            return "$name : FAILED - exporter didn't return IIS metrics, settings put back"
        }
        $state = "IIS collector turned on ($where)"
    }
    $m = (Invoke-WebRequest -UseBasicParsing 'http://localhost:9182/metrics' -TimeoutSec 60).Content
    $sites = ([regex]::Matches($m, 'windows_iis_requests_total\{[^}]*site="([^"]+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique) -join ', '
    $pools = ([regex]::Matches($m, 'windows_iis_worker_requests_total\{app="([^"]+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique) -join ', '
    "$name : $state. Sites: $sites. App pools: $pools"
}

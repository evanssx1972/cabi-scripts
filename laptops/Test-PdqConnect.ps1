<#
.SYNOPSIS
    Checks the PDQ Connect API key and shows what device data (incl. warranty) the API returns, so the laptop
    estate collector can be matched to it. Read-only.

.DESCRIPTION
    1. Asks for the PDQ Connect API key (Settings > API keys) and stores it encrypted for your Windows account (DPAPI).
    2. Calls GET /v1/api/devices and reports the total device count.
    3. Tries the optional 'includes' sections one by one and notes which ones the API accepts.
    4. Saves 3 sample devices (all fields, every accepted section) to pdq-sample.json next to this script - no key in it.
    5. Lists which fields look like hostname / serial / model / chassis / user / last seen / warranty.
    -ExportCsv also writes every device (main fields) to pdq-devices.csv.

.EXAMPLE
    .\Test-PdqConnect.ps1
.EXAMPLE
    .\Test-PdqConnect.ps1 -ExportCsv
.EXAMPLE
    .\Test-PdqConnect.ps1 -ResetKey      # ask for a new key
#>
[CmdletBinding()]
param(
    [string] $BaseUrl = 'https://app.pdq.com/v1/api',
    [switch] $ExportCsv,
    [switch] $ResetKey,
    [string] $OutFolder = $PSScriptRoot
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$keyStore = Join-Path $env:APPDATA 'CABI\pdq-connect.key'

# ---------------------------------------------------------------- API key
if ($ResetKey -or -not (Test-Path $keyStore)) {
    $sec = Read-Host 'PDQ Connect API key' -AsSecureString
    New-Item -ItemType Directory -Force -Path (Split-Path $keyStore) | Out-Null
    $sec | ConvertFrom-SecureString | Set-Content -Path $keyStore
    Write-Host "Key stored encrypted for $env:USERNAME in $keyStore" -ForegroundColor DarkGray
}
$sec = Get-Content $keyStore | ConvertTo-SecureString
$key = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
$hdr = @{ Authorization = "Bearer $key"; Accept = 'application/json' }

function Get-Pdq([string]$path) {
    for ($try = 1; ; $try++) {
        try { return Invoke-RestMethod -Uri ($BaseUrl + $path) -Headers $hdr -Method Get -TimeoutSec 90 -UseBasicParsing }
        catch {
            $code = 0; try { $code = [int]$_.Exception.Response.StatusCode } catch { }
            if ($code -eq 429 -and $try -lt 4) { Start-Sleep -Seconds (20 * $try); continue }
            throw "GET $path -> HTTP $code $($_.ErrorDetails.Message)"
        }
    }
}

# ---------------------------------------------------------------- 1. key + count
try { $r = Get-Pdq '/devices?pageSize=5&page=1' }
catch { Write-Host "API call failed: $_" -ForegroundColor Red; Write-Host 'Check the key (Settings > API keys in PDQ Connect) and run with -ResetKey.'; return }
$items = @(if ($r.data) { $r.data } else { $r })
Write-Host "`nPDQ Connect API OK." -ForegroundColor Green
if ($r.meta) { Write-Host ("meta: " + ($r.meta | ConvertTo-Json -Compress)) }
$pages = [int]$r.meta.totalPages
if ($pages) { Write-Host "Devices: about $($pages * 5) (pages of 5: $pages)" }

# ---------------------------------------------------------------- 2. optional sections
$candidates = 'activeDirectory','activeDirectoryGroups','customFields','disks','drivers','features','networking','processors',
              'software','updates','windowsUpdate','warranty','hardware','bios','users','groups'
$ok = @()
foreach ($c in $candidates) {
    try { $null = Get-Pdq "/devices?pageSize=1&page=1&includes=$c"; $ok += $c; Write-Host "  includes=$c  accepted" -ForegroundColor Green }
    catch { Write-Host "  includes=$c  not accepted" -ForegroundColor DarkGray }
    Start-Sleep -Milliseconds 400       # stay well under 300 requests / 2 minutes
}
$inc = if ($ok) { '&includes=' + (($ok | Where-Object { $_ -notin 'software','updates','drivers','features','windowsUpdate' }) -join ',') } else { '' }

# ---------------------------------------------------------------- 3. sample devices
$s = Get-Pdq "/devices?pageSize=3&page=1$inc"
$sample = @(if ($s.data) { $s.data } else { $s })
$samplePath = Join-Path $OutFolder 'pdq-sample.json'
[IO.File]::WriteAllText($samplePath, ($sample | ConvertTo-Json -Depth 12), (New-Object Text.UTF8Encoding($false)))
Write-Host "`nSaved 3 sample devices (all fields) to $samplePath" -ForegroundColor Cyan

# ---------------------------------------------------------------- 4. which fields matter
function Get-Paths($o, [string]$prefix = '') {
    if ($null -eq $o) { return }
    if ($o -is [System.Management.Automation.PSCustomObject]) {
        foreach ($p in $o.PSObject.Properties) { Get-Paths $p.Value ($(if ($prefix) { "$prefix.$($p.Name)" } else { $p.Name })) }
    } elseif ($o -is [array]) { if ($o.Count) { Get-Paths $o[0] "$prefix[0]" } }
    else { [pscustomobject]@{ Field = $prefix; Example = "$o" } }
}
$paths = @(Get-Paths $sample[0])
$want = [ordered]@{
    'Hostname'     = 'host|^name$|\.name$|computer'
    'Serial'       = 'serial|servicetag'
    'Make/model'   = 'model|manufactur|vendor'
    'Chassis'      = 'chassis|formfactor|systemtype|pcsystem'
    'User'         = 'user|logon|loggedon'
    'Last seen'    = 'online|seen|checkin|lastscan|updatedat'
    'Warranty/age' = 'warrant|ship|purchase|manufacturedate|coverage|expir'
    'IP'           = 'ip|address'
}
Write-Host "`nFields found on the first device:" -ForegroundColor Cyan
foreach ($k in $want.Keys) {
    $hits = $paths | Where-Object { $_.Field -match "(?i)$($want[$k])" } | Select-Object -First 6
    if ($hits) { foreach ($h in $hits) { '{0,-13} {1,-45} {2}' -f $k, $h.Field, ($h.Example.Substring(0, [Math]::Min(40, $h.Example.Length))) } }
    else { Write-Host ('{0,-13} (none found)' -f $k) -ForegroundColor Yellow }
}

# ---------------------------------------------------------------- 5. optional full export
if ($ExportCsv) {
    $all = @(); $page = 1
    do {
        $p = Get-Pdq "/devices?pageSize=100&page=$page$inc"
        $all += @(if ($p.data) { $p.data } else { $p })
        $page++; Start-Sleep -Milliseconds 500
    } while ($p.meta -and $page -le [int]$p.meta.totalPages)
    $csvPath = Join-Path $OutFolder 'pdq-devices.csv'
    $all | ForEach-Object {
        $d = $_; $row = [ordered]@{}
        foreach ($pp in $d.PSObject.Properties) { if ($pp.Value -isnot [array] -and $pp.Value -isnot [System.Management.Automation.PSCustomObject]) { $row[$pp.Name] = $pp.Value } }
        [pscustomobject]$row
    } | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8
    Write-Host "`n$($all.Count) devices written to $csvPath" -ForegroundColor Cyan
}
Write-Host "`nNext: tell Claude it's done - it will read pdq-sample.json from C:\scripts\laptops and match the collector to these fields."

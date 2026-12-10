<#
.SYNOPSIS
    Builds a software end-of-life (EOL) catalogue from a Xensam inventory export,
    enriched with live lifecycle dates from https://endoflife.date, for use in Grafana.

.DESCRIPTION
    1. Reads a Xensam software inventory export (CSV, or XLSX if the ImportExcel module is installed).
    2. Maps each product name to an endoflife.date product slug using product-map.csv.
    3. Works out the release cycle (e.g. Windows Server 2019, SQL Server 15.0, Ubuntu 22.04).
    4. Adds anything Xensam can't see (appliances, PaaS) from manual-inventory.csv.
    5. Pulls EOL dates from the endoflife.date v1 API and writes:
         eol-catalogue.json   - read by the Grafana dashboard (Infinity data source)
         eol-catalogue.csv    - same data for Excel / reporting
         eol-unmapped.csv     - Xensam products with no mapping, sorted by installs (extend product-map.csv from this)

.EXAMPLE
    .\Build-EolCatalogue.ps1 -XensamExport .\xensam-software.csv -OutputPath \\web01\grafana-data\eol

.EXAMPLE
    # Column names differ in your export? Name them explicitly:
    .\Build-EolCatalogue.ps1 -XensamExport .\export.csv -ProductColumn 'Product' -VersionColumn 'Version' `
        -PublisherColumn 'Manufacturer' -CountColumn 'Installations'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $XensamExport,
    [string] $MapFile          = (Join-Path $PSScriptRoot 'product-map.csv'),
    [string] $ManualFile       = (Join-Path $PSScriptRoot 'manual-inventory.csv'),
    [string] $CustomLifecycleFile = (Join-Path $PSScriptRoot 'custom-lifecycle.csv'),
    [string] $OutputPath       = $PSScriptRoot,
    [string] $ProductColumn,
    [string] $VersionColumn,
    [string] $PublisherColumn,
    [string] $CountColumn,
    [string] $ApiBase          = 'https://endoflife.date/api/v1',
    [string] $Proxy
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ---------- helpers ----------
function Find-Column([object[]] $Headers, [string] $Explicit, [string[]] $Candidates) {
    if ($Explicit) {
        if ($Headers -notcontains $Explicit) { throw "Column '$Explicit' not found. Columns are: $($Headers -join ', ')" }
        return $Explicit
    }
    foreach ($c in $Candidates) {
        $hit = $Headers | Where-Object { $_ -match "^\s*$c\s*$" } | Select-Object -First 1
        if ($hit) { return $hit }
    }
    foreach ($c in $Candidates) {
        $hit = $Headers | Where-Object { $_ -match $c } | Select-Object -First 1
        if ($hit) { return $hit }
    }
    return $null
}

function Get-Years([string] $Text) {
    if (-not $Text) { return @() }
    @([regex]::Matches($Text, '\b(19|20)\d\d\b') | ForEach-Object Value)
}

$script:ReleaseCache = @{}
function Get-Releases([string] $Slug) {
    if ($script:ReleaseCache.ContainsKey($Slug)) { return $script:ReleaseCache[$Slug] }
    # Products endoflife.date doesn't cover (FortiAnalyzer, FortiClient EMS, FortiClient...) come from custom-lifecycle.csv
    $custom = @($script:CustomLifecycle | Where-Object { $_.Slug -eq $Slug })
    if ($custom) {
        $today = (Get-Date).Date
        $rel = foreach ($c in $custom) {
            $eolD = if ($c.EolDate) { [datetime]$c.EolDate } else { $null }
            $eoaD = if ($c.EndOfEngineeringSupport) { [datetime]$c.EndOfEngineeringSupport } else { $null }
            [pscustomobject]@{
                name = $c.Cycle; label = $c.Label; releaseDate = $c.ReleaseDate
                eoasFrom = $c.EndOfEngineeringSupport; eolFrom = $c.EolDate; eoesFrom = $null
                isEol = [bool]($eolD -and $eolD -le $today); isMaintained = -not ($eoaD -and $eoaD -le $today)
                latest = $null; link = $c.Source; custom = $true
            }
        }
        $script:ReleaseCache[$Slug] = @($rel)
        return @($rel)
    }
    $params = @{ Uri = "$ApiBase/products/$Slug"; Headers = @{ Accept = 'application/json' } }
    if ($Proxy) { $params.Proxy = $Proxy; $params.ProxyUseDefaultCredentials = $true }
    try {
        $resp = Invoke-RestMethod @params
        $rel  = @($resp.result.releases)
    } catch {
        Write-Warning "endoflife.date lookup failed for '$Slug': $($_.Exception.Message)"
        $rel = @()
    }
    $script:ReleaseCache[$Slug] = $rel
    Start-Sleep -Milliseconds 150   # be polite to a free community API
    return $rel
}

# Windows 10/11 client: work out e.g. '11-22h2-e' from OS name + DisplayVersion or build number.
# Enterprise/Education/IoT = 'e' servicing channel, Home/Pro = 'w'. LTSC/LTSB = '-e-lts'.
$script:WinBuilds = @{
    '10240' = '10|1507'; '14393' = '10|1607'; '17763' = '10|1809'; '19041' = '10|2004'; '19042' = '10|20h2'
    '19043' = '10|21h1'; '19044' = '10|21h2'; '19045' = '10|22h2'; '22000' = '11|21h2'; '22621' = '11|22h2'
    '22631' = '11|23h2'; '26100' = '11|24h2'; '26200' = '11|25h2'
}
function Resolve-WindowsClient([object[]] $Releases, [string] $Product, [string] $Version) {
    $text = "$Product $Version"
    $major = if ($text -match 'Windows\s+(10|11)\b') { $Matches[1] } else { $null }
    $fv = $null
    if ($text -match '\b(\d{2}H\d)\b') { $fv = $Matches[1].ToLower() }
    elseif ($text -match '\b(1507|1511|1607|1703|1709|1803|1809|1903|1909|2004)\b') { $fv = $Matches[1] }
    elseif ($text -match '\b(1\d{4}|2\d{4})\b' -and $script:WinBuilds.ContainsKey($Matches[1])) {
        $parts = $script:WinBuilds[$Matches[1]] -split '\|'; if (-not $major) { $major = $parts[0] }; $fv = $parts[1]
        if ($Matches[1] -eq '22000' -or $Matches[1] -ge '22621') { $major = '11' }
    }
    if (-not $major -or -not $fv) { return $null }
    $ch  = if ($text -match 'Enterprise|Education|IoT') { 'e' } else { 'w' }
    $iot = $text -match 'IoT'
    $candidates = @()
    if ($text -match 'LTSC|LTSB') { if ($iot) { $candidates += "$major-$fv-iot-lts" }; $candidates += "$major-$fv-e-lts" }
    $candidates += "$major-$fv-$ch", "$major-$fv"
    foreach ($c in $candidates) {
        $r = $Releases | Where-Object { $_.name -eq $c } | Select-Object -First 1
        if ($r) { return [pscustomobject]@{ Release = $r; By = 'windows-build' } }
    }
    return $null
}

function Resolve-Release([object[]] $Releases, [string] $Product, [string] $Version, [string] $FixedCycle) {
    if (-not $Releases) { return $null }
    if ($FixedCycle) {
        $r = $Releases | Where-Object { $_.name -eq $FixedCycle } | Select-Object -First 1
        if ($r) { return [pscustomobject]@{ Release = $r; By = 'fixed' } }
    }
    if ($Releases[0].PSObject.Properties['name'] -and ($Releases | Where-Object { $_.name -like '11-*' } | Select-Object -First 1)) {
        return Resolve-WindowsClient $Releases $Product $Version
    }
    $norm   = ($Product.ToLower() -replace '\s+r2\b', '-r2')
    $tokens = @($norm -split '[\s\(\),/_]+' | Where-Object { $_ })

    # 1. A release name appears as a whole word in the product name (Windows Server 2019, Ubuntu 22.04, Exchange 2016)
    $hit = $Releases | Where-Object { $tokens -contains ([string]$_.name).ToLower() } |
           Sort-Object { ([string]$_.name).Length } -Descending | Select-Object -First 1
    if ($hit) { return [pscustomobject]@{ Release = $hit; By = 'name' } }

    # 2. Year in product name matches year in release label (SQL Server 2016 -> '2016 SP3'); take the latest-supported one
    $years = @(Get-Years $Product)
    if ($years) {
        $hit = $Releases | Where-Object { $ly = @(Get-Years ([string]$_.label)); $ly -and ($years -contains $ly[0]) } |
               Sort-Object { if ($_.eolFrom) { [datetime]$_.eolFrom } else { [datetime]::MaxValue } } -Descending |
               Select-Object -First 1
        if ($hit) { return [pscustomobject]@{ Release = $hit; By = 'label-year' } }
    }

    # 3. Version prefix on a dot boundary (8.0.11 -> 8.0, 20.11.1 -> 20, 3.12.4 -> 3.12)
    $versions = @($Version) + @($tokens | Where-Object { $_ -match '^\d+(\.\d+)+' }) | Where-Object { $_ }
    foreach ($v in $versions) {
        $hit = $Releases | Where-Object { $n = [string]$_.name; $v -eq $n -or $v.StartsWith("$n.") } |
               Sort-Object { ([string]$_.name).Length } -Descending | Select-Object -First 1
        if ($hit) { return [pscustomobject]@{ Release = $hit; By = 'version' } }
    }
    return $null
}

# ---------- load inputs ----------
if (-not (Test-Path $XensamExport)) { throw "Xensam export not found: $XensamExport" }
if ($XensamExport -match '\.xlsx$') {
    if (-not (Get-Module -ListAvailable ImportExcel)) { throw "XLSX needs the ImportExcel module (Install-Module ImportExcel) - or export from Xensam as CSV." }
    $raw = @(Import-Excel -Path $XensamExport)
} else {
    $raw = @(Import-Csv -Path $XensamExport)
}
if (-not $raw) { throw "No rows in $XensamExport" }

$headers  = @($raw[0].PSObject.Properties.Name)
$colProd  = Find-Column $headers $ProductColumn   @('Product', 'Software', 'Product name', 'Software name', 'Name', 'Title', 'Application')
$colVer   = Find-Column $headers $VersionColumn   @('Version', 'Product version', 'Software version', 'Release')
$colPub   = Find-Column $headers $PublisherColumn @('Publisher', 'Manufacturer', 'Vendor')
$colCount = Find-Column $headers $CountColumn     @('Installations', 'Installs', 'Devices', 'Device count', 'Count', 'Instances', 'Quantity')
$colCycle = Find-Column $headers $null @('Cycle')
$colDev   = Find-Column $headers $null @('Computer', 'ComputerName', 'Hostname', 'Host name', 'Device name', 'Device', 'Machine', 'Server')
if (-not $colProd) { throw "Could not find a product name column. Columns are: $($headers -join ', '). Use -ProductColumn." }
Write-Host "Xensam columns -> product: '$colProd'  version: '$colVer'  publisher: '$colPub'  count: '$colCount' (one row = one install if blank)  device: '$colDev'  cycle: '$colCycle'"

$script:CustomLifecycle = if (Test-Path $CustomLifecycleFile) { @(Import-Csv $CustomLifecycleFile | Where-Object { $_.Slug -and $_.Cycle }) } else { @() }
$map = @(Import-Csv $MapFile | Where-Object { $_.Pattern -and $_.Slug })
$manual = if (Test-Path $ManualFile) { @(Import-Csv $ManualFile | Where-Object { $_.Slug }) } else { @() }

# ---------- map Xensam rows ----------
$mapped   = [System.Collections.Generic.List[object]]::new()
$unmapped = [System.Collections.Generic.List[object]]::new()

foreach ($row in $raw) {
    $product = [string]$row.$colProd
    if ([string]::IsNullOrWhiteSpace($product)) { continue }
    $version   = if ($colVer)   { [string]$row.$colVer }   else { '' }
    $publisher = if ($colPub)   { [string]$row.$colPub }   else { '' }
    $count     = 1
    if ($colCount) { $n = 0; if ([int]::TryParse(([string]$row.$colCount -replace '[^\d]', ''), [ref]$n)) { $count = $n } }

    $rule = $map | Where-Object {
        $product -match $_.Pattern -and (-not $_.Exclude -or $product -notmatch $_.Exclude)
    } | Select-Object -First 1

    $cyc    = if ($colCycle) { ([string]$row.$colCycle).Trim() } else { '' }
    $device = if ($colDev)   { ([string]$row.$colDev).Trim() }   else { '' }
    $rec = [pscustomobject]@{ Product = $product.Trim(); Version = $version.Trim(); Publisher = $publisher.Trim(); Installs = $count; Rule = $rule; Cycle = $cyc; Device = $device }
    if ($rule) { $mapped.Add($rec) } else { $unmapped.Add($rec) }
}

foreach ($m in $manual) {
    $n = 1; [void][int]::TryParse([string]$m.Installs, [ref]$n)
    $mapped.Add([pscustomobject]@{
        Product = $m.Product; Version = $m.Cycle; Publisher = ''; Installs = $n; Cycle = $m.Cycle; Device = ''
        Rule    = [pscustomobject]@{ Slug = $m.Slug; Cycle = $m.Cycle; Category = $m.Category; Owner = $m.Owner; Manual = $true; Notes = $m.Notes }
    })
}

# ---------- resolve against endoflife.date ----------
$today   = (Get-Date).Date
$grouped = @{}
foreach ($rec in $mapped) {
    $rule = $rec.Rule
    $rels = Get-Releases $rule.Slug
    $fixed = if ($rule.Cycle) { $rule.Cycle } else { $rec.Cycle }
    $res  = Resolve-Release $rels $rec.Product $rec.Version $fixed
    $cycle = if ($res) { [string]$res.Release.name } else { '?' }
    $key   = "$($rule.Slug)|$cycle"
    if (-not $grouped.ContainsKey($key)) {
        $grouped[$key] = [pscustomobject]@{
            Rule = $rule; Res = $res; Products = [System.Collections.Generic.HashSet[string]]::new()
            Versions = [System.Collections.Generic.HashSet[string]]::new(); Installs = 0
            Devices  = [System.Collections.Generic.HashSet[string]]::new()
        }
    }
    $g = $grouped[$key]
    [void]$g.Products.Add($rec.Product)
    if ($rec.Version) { [void]$g.Versions.Add($rec.Version) }
    if ($rec.Device)  { [void]$g.Devices.Add($rec.Device) }
    $g.Installs += $rec.Installs
}

$items = foreach ($g in $grouped.Values) {
    $r = if ($g.Res) { $g.Res.Release } else { $null }
    $eol = $null; $days = $null; $status = 'Unknown'
    if ($r) {
        if ($r.eolFrom) { $eol = [datetime]$r.eolFrom; $days = [int]($eol - $today).TotalDays }
        $ext = $null; if ($r.PSObject.Properties['eoesFrom'] -and $r.eoesFrom) { $ext = [datetime]$r.eoesFrom }
        $status = if (($r.isEol -or ($null -ne $days -and $days -lt 0)) -and $ext -and $ext -gt $today) { 'EOL - extended support only' }
                  elseif ($r.isEol -or ($null -ne $days -and $days -lt 0)) { 'EOL' }
                  elseif ($null -eq $days -and $r.PSObject.Properties['custom']) { 'Unknown' }
                  elseif ($null -eq $days)  { 'Supported' }
                  elseif ($days -le 180)    { 'EOL within 6 months' }
                  elseif ($days -le 365)    { 'EOL within 12 months' }
                  else                      { 'Supported' }
    }
    $prop = { param($o, $n) if ($o -and $o.PSObject.Properties[$n]) { $o.$n } else { $null } }
    $latest = & $prop $r 'latest'
    $versions = @($g.Versions | Sort-Object)
    $devices  = @($g.Devices | Sort-Object)
    [pscustomobject][ordered]@{
        product         = (@($g.Products | Sort-Object) -join '; ')
        slug            = $g.Rule.Slug
        cycle           = if ($r) { [string]$r.name } else { '' }
        release         = if ($r) { [string]$r.label } else { '(cycle not matched - set Cycle in map)' }
        category        = $g.Rule.Category
        owner           = $g.Rule.Owner
        installs        = $g.Installs
        versionsSeen    = (($versions | Select-Object -First 8) -join ', ') + $(if ($versions.Count -gt 8) { " (+$($versions.Count - 8) more)" } else { '' })
        deviceCount     = $devices.Count
        devices         = (($devices | Select-Object -First 25) -join ', ') + $(if ($devices.Count -gt 25) { " (+$($devices.Count - 25) more)" } else { '' })
        releaseDate     = & $prop $r 'releaseDate'
        endOfActive     = & $prop $r 'eoasFrom'
        extendedSupportEnd = & $prop $r 'eoesFrom'
        eolDate         = if ($eol) { $eol.ToString('yyyy-MM-dd') } else { $null }
        daysToEol       = $days
        status          = $status
        isMaintained    = & $prop $r 'isMaintained'
        latestPatch     = & $prop $latest 'name'
        matchedBy       = if ($g.Rule.PSObject.Properties['Manual']) { 'manual' } elseif ($g.Res) { $g.Res.By } else { 'none' }
        link            = if ($r -and $r.PSObject.Properties['link'] -and $r.link -and $script:CustomLifecycle.Slug -contains $g.Rule.Slug) { $r.link } else { "https://endoflife.date/$($g.Rule.Slug)" }
        notes           = if ($g.Rule.PSObject.Properties['Notes'] -and $g.Rule.Notes) { $g.Rule.Notes } elseif ($r -and -not $r.eolFrom -and $r.PSObject.Properties['custom']) { 'Add dates to custom-lifecycle.csv' } elseif ($r -and -not $r.eolFrom) { 'No fixed EOL date - check vendor policy' } else { '' }
    }
}
$items = @($items | Sort-Object @{ e = { if ($null -eq $_.daysToEol) { [int]::MaxValue } else { $_.daysToEol } } }, product)

$unmappedSummary = @($unmapped | Group-Object Product | ForEach-Object {
    [pscustomobject][ordered]@{
        product   = $_.Name
        publisher = ($_.Group | Select-Object -First 1).Publisher
        installs  = [int]($_.Group | Measure-Object Installs -Sum).Sum
        versions  = (@($_.Group.Version | Where-Object { $_ } | Sort-Object -Unique) | Select-Object -First 5) -join ', '
    }
} | Sort-Object installs -Descending)

$byYear = @($items | Where-Object eolDate | Group-Object { $_.eolDate.Substring(0, 4) } | Sort-Object Name | ForEach-Object {
    [pscustomobject]@{ year = $_.Name; releases = $_.Count; installs = [int]($_.Group | Measure-Object installs -Sum).Sum }
})

$count = { param($s) @($items | Where-Object status -eq $s).Count }
$doc = [ordered]@{
    generatedUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    source       = "Xensam export: $(Split-Path $XensamExport -Leaf); lifecycle data: endoflife.date"
    summary      = [ordered]@{
        releasesTracked  = $items.Count
        eol              = & $count 'EOL'
        eolWithin6m      = & $count 'EOL within 6 months'
        eolWithin12m     = & $count 'EOL within 12 months'
        eolExtended      = & $count 'EOL - extended support only'
        supported        = & $count 'Supported'
        unknown          = & $count 'Unknown'
        eolInstalls      = [int](@($items | Where-Object { $_.status -in 'EOL', 'EOL - extended support only' }) | Measure-Object installs -Sum).Sum
        unmappedProducts = $unmappedSummary.Count
    }
    byYear       = $byYear
    items        = $items
    unmapped     = @($unmappedSummary | Select-Object -First 200)
}

# ---------- write outputs ----------
New-Item -ItemType Directory -Force -Path $OutputPath | Out-Null
# UTF-8 without BOM so Grafana's JSON parser is happy (Windows PowerShell 5.1 adds a BOM with -Encoding UTF8)
[System.IO.File]::WriteAllText((Join-Path (Resolve-Path $OutputPath) 'eol-catalogue.json'), ($doc | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
$items | Export-Csv -NoTypeInformation -Encoding UTF8 (Join-Path $OutputPath 'eol-catalogue.csv')
$unmappedSummary | Export-Csv -NoTypeInformation -Encoding UTF8 (Join-Path $OutputPath 'eol-unmapped.csv')

$s = $doc.summary
Write-Host ("Done. {0} releases tracked | EOL: {1} | <=6m: {2} | <=12m: {3} | supported: {4} | unknown: {5} | unmapped products: {6}" -f `
    $s.releasesTracked, $s.eol, $s.eolWithin6m, $s.eolWithin12m, $s.supported, $s.unknown, $s.unmappedProducts)
Write-Host "Output: $OutputPath"

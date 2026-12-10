<#
.SYNOPSIS
  VMware-exit facts from Grafana/Prometheus: no vCenter, WinRM or array logins needed. Read-only.

.DESCRIPTION
  Asks CABI Grafana's Prometheus data source (through the Grafana API) for:
    1 every VMware VM: cluster, power, vCPU, RAM, plus its OS from the server-estate collector -> Windows/Linux split
    2 Hyper-V VMs already on HQ-HV1 (server-estate collector)
    3 30-day headroom per VMware cluster: p95 and peak RAM/CPU, with the largest host down
    4 Hyper-V host RAM (windows_exporter), now and 30-day peak
    5 SAN pools: ME5 pools, volumes and thin overcommit; Compellent disk folders; 30-day latency
    6 a list of the relevant metric names in Prometheus (so gaps can be closed)
  Writes summary-grafana.md and CSVs to .\out\grafana_<yyyy-MM-dd_HHmm>\.

  Grafana cannot see: VM firmware (BIOS/UEFI), RDM disks, DRS rules, port groups/VLANs, licences.
  Those come from Get-VMwareExitFacts.ps1.

.EXAMPLE
  cd C:\Scripts\vmware-exit
  .\Get-GrafanaFacts.ps1                 # asks for a Grafana service account token (Viewer is enough)
  $env:GRAFANA_TOKEN = 'glsa_...'; .\Get-GrafanaFacts.ps1
#>
[CmdletBinding()]
param(
    [string]$Grafana = 'https://internal-grafana.cabi.org',
    [string]$DsUid = 'PBFA97CFB590B2093',               # Prometheus data source
    [string]$HyperVHostPattern = '(?i)hq-hv',            # matches the Hyper-V hosts in windows_exporter's instance label
    [string]$OutRoot = '',                            # default: .\out next to this script
    [int]$Days = 30,
    [int]$GrowthDays = 10                                # Prometheus currently keeps about 12 days
)
$ErrorActionPreference = 'Stop'
if (-not $OutRoot) {
    $here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    $OutRoot = Join-Path $here 'out'
}
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$token = $env:GRAFANA_TOKEN
if (-not $token) {
    $sec = Read-Host 'Grafana service account token (Viewer role is enough)' -AsSecureString
    $token = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
}
$headers = @{ Authorization = "Bearer $token" }
$base = "$($Grafana.TrimEnd('/'))/api/datasources/proxy/uid/$DsUid/api/v1"
$Out = Join-Path $OutRoot ('grafana_' + (Get-Date -Format 'yyyy-MM-dd_HHmm'))
New-Item -ItemType Directory -Path $Out -Force | Out-Null
$problems = [System.Collections.Generic.List[string]]::new()
$R = "[${Days}d:1h]"

function Invoke-Prom([string]$q) {
    # -> list of objects: every label as a property, plus Value (number)
    try {
        $r = Invoke-RestMethod -Uri "$base/query?query=$([uri]::EscapeDataString($q))" -Headers $headers -TimeoutSec 120
    } catch { $problems.Add("query failed: $q :: $($_.Exception.Message)"); return @() }
    if ($r.status -ne 'success') { $problems.Add("query error: $q"); return @() }
    @($r.data.result | ForEach-Object {
        $o = [ordered]@{}
        foreach ($p in $_.metric.PSObject.Properties) { $o[$p.Name] = $p.Value }
        $o['Value'] = [double]$_.value[1]
        [pscustomobject]$o
    })
}
function ConvertTo-MdTable($rows, [string[]]$cols) {
    if (-not $rows) { return '_no data_' }
    $head = '| ' + ($cols -join ' | ') + ' |'
    $sep = '|' + (($cols | ForEach-Object { '---' }) -join '|') + '|'
    $body = foreach ($r in $rows) { '| ' + (($cols | ForEach-Object { "$($r.$_)" -replace '\|', '/' }) -join ' | ') + ' |' }
    (@($head, $sep) + @($body)) -join "`n"
}
function Save-Csv($rows, [string]$name) {
    if ($rows) { $rows | Export-Csv -Path (Join-Path $Out "$name.csv") -NoTypeInformation -Encoding UTF8 }
}
function Get-ShortName([string]$n) { ((($n -split '[\s(\[]')[0]) -split '\.')[0].ToUpperInvariant() }
function Get-Family([string]$os) {
    if ($os -match '(?i)windows') { 'windows' }
    elseif ($os -match '(?i)linux|ubuntu|red ?hat|rhel|centos|debian|suse|rocky|alma|oracle|photon|coreos') { 'linux' }
    elseif ($os) { 'other' } else { 'unknown' }
}
function GB($bytes) { [math]::Round($bytes / 1GB) }
function TB($bytes) { [math]::Round($bytes / 1TB, 1) }

Write-Host "Checking Grafana access..." -ForegroundColor Green
try { Invoke-RestMethod -Uri "$base/query?query=up" -Headers $headers -TimeoutSec 30 | Out-Null }
catch { throw "Grafana refused the query ($($_.Exception.Message)). Check the token and that it can use the Prometheus data source." }

# ------------------------------------------------------------------ OS for every server (server-estate collector)
Write-Host "  server estate (OS per VM)..." -ForegroundColor Cyan
$estate = Invoke-Prom 'max by (hostname, platform, hypervisor, os_name, power, status) (server_device_last_seen_timestamp)'
$osByName = @{}
foreach ($e in $estate) { $k = Get-ShortName $e.hostname; if ($k -and -not $osByName.ContainsKey($k)) { $osByName[$k] = $e } }

# ------------------------------------------------------------------ 1. VMware VMs
Write-Host "  VMware VMs..." -ForegroundColor Cyan
$pw = Invoke-Prom 'max by (vm_name, cluster_name, host_name) (vmware_vm_power_state)'
$cpu = @{}; foreach ($x in (Invoke-Prom 'max by (vm_name) (vmware_vm_num_cpu)')) { $cpu[$x.vm_name] = $x.Value }
$mem = @{}; foreach ($x in (Invoke-Prom 'max by (vm_name) (vmware_vm_memory_max)')) { $mem[$x.vm_name] = $x.Value }      # MB
$snap = @{}; foreach ($x in (Invoke-Prom 'max by (vm_name) (vmware_vm_snapshots)')) { $snap[$x.vm_name] = $x.Value }
$vmRows = @($pw | Sort-Object cluster_name, vm_name | ForEach-Object {
    $e = $osByName[(Get-ShortName $_.vm_name)]
    $os = if ($e) { if ($e.os_name) { $e.os_name } else { '' } } else { '' }
    [pscustomobject]@{
        Cluster   = $_.cluster_name
        VM        = $_.vm_name
        Host      = $_.host_name
        Power     = if ($_.Value -eq 1) { 'on' } else { 'off' }
        vCPU      = $cpu[$_.vm_name]
        RamGB     = if ($mem[$_.vm_name]) { [math]::Round($mem[$_.vm_name] / 1024, 1) } else { '' }
        OS        = $os
        Family    = Get-Family $os
        Snapshots = $snap[$_.vm_name]
    }
})
Save-Csv $vmRows 'vmware-vms'
$clusters = @($vmRows.Cluster | Where-Object { $_ } | Sort-Object -Unique)
$famRows = foreach ($scope in (@($clusters) + @('All clusters'))) {
    $set = if ($scope -eq 'All clusters') { $vmRows } else { @($vmRows | Where-Object Cluster -eq $scope) }
    foreach ($g in ($set | Group-Object Family | Sort-Object Name)) {
        $on = @($g.Group | Where-Object Power -eq 'on')
        [pscustomobject]@{ Cluster = $scope; Family = $g.Name; VMs = $g.Count; PoweredOn = $on.Count
            vCPU_on = ($on | Measure-Object vCPU -Sum).Sum; RamGB_on = [math]::Round(($on | Measure-Object RamGB -Sum).Sum) }
    }
}
$winVer = @($vmRows | Where-Object Family -eq 'windows' | Group-Object OS | Sort-Object Count -Descending |
    ForEach-Object { [pscustomobject]@{ OS = $_.Name; VMs = $_.Count; PoweredOn = @($_.Group | Where-Object Power -eq 'on').Count } })
$linVer = @($vmRows | Where-Object Family -eq 'linux' | Group-Object OS | Sort-Object Count -Descending |
    ForEach-Object { [pscustomobject]@{ OS = $_.Name; VMs = $_.Count; PoweredOn = @($_.Group | Where-Object Power -eq 'on').Count } })
$noOs = @($vmRows | Where-Object Family -eq 'unknown')
$otherOs = @($vmRows | Where-Object Family -eq 'other' | Group-Object OS | Sort-Object Count -Descending |
    ForEach-Object { [pscustomobject]@{ OS = $_.Name; VMs = $_.Count; PoweredOn = @($_.Group | Where-Object Power -eq 'on').Count; Examples = (@($_.Group | Select-Object -First 4).VM -join ', ') } })

# ------------------------------------------------------------------ 2. Hyper-V VMs already on HQ-HV1
$hvVms = @($estate | Where-Object { $_.platform -match '(?i)hyper-v vm' } | Sort-Object hypervisor, hostname | ForEach-Object {
    [pscustomobject]@{ VM = $_.hostname; HyperVHost = $_.hypervisor; Power = $_.power; OS = $_.os_name; Family = Get-Family $_.os_name } })
Save-Csv $hvVms 'hyperv-vms'

# ------------------------------------------------------------------ 3. VMware headroom, last $Days days
Write-Host "  VMware headroom ($Days days)..." -ForegroundColor Cyan
function ByCluster([string]$q) { $h = @{}; foreach ($x in (Invoke-Prom $q)) { $h[$x.cluster_name] = $x.Value }; $h }
$capMem = ByCluster 'sum by (cluster_name) (max by (cluster_name, host_name) (vmware_host_memory_max))'
$bigMem = ByCluster 'max by (cluster_name) (max by (cluster_name, host_name) (vmware_host_memory_max))'
$hosts  = ByCluster 'count by (cluster_name) (max by (cluster_name, host_name) (vmware_host_memory_max))'
$p95Mem = ByCluster "quantile_over_time(0.95, (sum by (cluster_name) (max by (cluster_name, host_name) (vmware_host_memory_usage)))$R)"
$maxMem = ByCluster "max_over_time((sum by (cluster_name) (max by (cluster_name, host_name) (vmware_host_memory_usage)))$R)"
$capCpu = ByCluster 'sum by (cluster_name) (max by (cluster_name, host_name) (vmware_host_cpu_max))'
$bigCpu = ByCluster 'max by (cluster_name) (max by (cluster_name, host_name) (vmware_host_cpu_max))'
$p95Cpu = ByCluster "quantile_over_time(0.95, (sum by (cluster_name) (max by (cluster_name, host_name) (vmware_host_cpu_usage)))$R)"
$maxCpu = ByCluster "max_over_time((sum by (cluster_name) (max by (cluster_name, host_name) (vmware_host_cpu_usage)))$R)"
$cover = Invoke-Prom "count_over_time((max(vmware_host_memory_max))$R)"
$coverDays = if ($cover) { [math]::Round($cover[0].Value / 24, 1) } else { 0 }
$headRows = foreach ($c in $clusters) {
    $n1Mem = $capMem[$c] - $bigMem[$c]; $n1Cpu = $capCpu[$c] - $bigCpu[$c]
    $cfg = [math]::Round((@($vmRows | Where-Object { $_.Cluster -eq $c -and $_.Power -eq 'on' }) | Measure-Object RamGB -Sum).Sum)
    [pscustomobject]@{
        Cluster              = $c
        Hosts                = $hosts[$c]
        RamGB                = [math]::Round($capMem[$c] / 1024)
        RamUsedP95GB         = [math]::Round($p95Mem[$c] / 1024)
        RamUsedPeakGB        = [math]::Round($maxMem[$c] / 1024)
        RamConfiguredOnGB    = $cfg
        RamP95Pct_N1         = if ($n1Mem) { [math]::Round(100 * $p95Mem[$c] / $n1Mem) } else { '' }
        RamPeakPct_N1        = if ($n1Mem) { [math]::Round(100 * $maxMem[$c] / $n1Mem) } else { '' }
        RamConfiguredPct_N1  = if ($n1Mem) { [math]::Round(100 * $cfg * 1024 / $n1Mem) } else { '' }
        CpuP95Pct_N1         = if ($n1Cpu) { [math]::Round(100 * $p95Cpu[$c] / $n1Cpu) } else { '' }
        CpuPeakPct_N1        = if ($n1Cpu) { [math]::Round(100 * $maxCpu[$c] / $n1Cpu) } else { '' }
    }
}
Save-Csv $headRows 'vmware-headroom'

# ------------------------------------------------------------------ 4. Hyper-V hosts (windows_exporter)
Write-Host "  Hyper-V hosts..." -ForegroundColor Cyan
$hvTotal = Invoke-Prom 'max by (instance) (windows_memory_physical_total_bytes or windows_cs_physical_memory_bytes)'
$hvFree = @{}; foreach ($x in (Invoke-Prom 'max by (instance) (windows_memory_available_bytes or windows_os_physical_memory_free_bytes)')) { $hvFree[$x.instance] = $x.Value }
$hvMin = @{}; foreach ($x in (Invoke-Prom "min_over_time((max by (instance) (windows_memory_available_bytes or windows_os_physical_memory_free_bytes))$R)")) { $hvMin[$x.instance] = $x.Value }
$hvCores = @{}; foreach ($x in (Invoke-Prom 'max by (instance) (windows_cpu_logical_processor or windows_cs_logical_processors or count by (instance) (windows_cpu_time_total{mode="idle"}))')) { $hvCores[$x.instance] = $x.Value }
$hvHosts = @($hvTotal | Where-Object { $_.instance -match $HyperVHostPattern } | Sort-Object instance | ForEach-Object {
    [pscustomobject]@{ Host = $_.instance; LogicalCPUs = $hvCores[$_.instance]; RamGB = GB $_.Value
        FreeNowGB = GB $hvFree[$_.instance]; FreeLowest30dGB = GB $hvMin[$_.instance] } })
Save-Csv $hvHosts 'hyperv-hosts'
$hvStaging = $null
if ($hvHosts.Count -ge 2) {
    $big = ($hvHosts | Measure-Object RamGB -Maximum).Maximum
    $used = ($hvHosts | ForEach-Object { $_.RamGB - $_.FreeLowest30dGB } | Measure-Object -Sum).Sum
    $hvStaging = [math]::Max(0, ($hvHosts | Measure-Object RamGB -Sum).Sum - $big - $used - 8 * $hvHosts.Count)
}

# ------------------------------------------------------------------ 5. Storage arrays
Write-Host "  storage arrays..." -ForegroundColor Cyan
$meSize = Invoke-Prom 'max by (array, pool) (me5_pool_size_bytes)'
$meAvail = @{}; foreach ($x in (Invoke-Prom 'max by (array, pool) (me5_pool_available_bytes)')) { $meAvail["$($x.array)|$($x.pool)"] = $x.Value }
$meSnap = @{}; foreach ($x in (Invoke-Prom 'max by (array, pool) (me5_pool_snapshot_bytes)')) { $meSnap["$($x.array)|$($x.pool)"] = $x.Value }
$meVolSize = @{}; foreach ($x in (Invoke-Prom 'sum by (array, pool) (me5_volume_size_bytes)')) { $meVolSize["$($x.array)|$($x.pool)"] = $x.Value }
$meVolAlloc = @{}; foreach ($x in (Invoke-Prom 'sum by (array, pool) (me5_volume_allocated_bytes)')) { $meVolAlloc["$($x.array)|$($x.pool)"] = $x.Value }
$meGrowth = @{}; foreach ($x in (Invoke-Prom "max by (array, pool) (me5_pool_size_bytes - me5_pool_available_bytes) - max by (array, pool) (me5_pool_size_bytes offset ${GrowthDays}d - me5_pool_available_bytes offset ${GrowthDays}d)")) { $meGrowth["$($x.array)|$($x.pool)"] = $x.Value }
$poolRows = @($meSize | ForEach-Object {
    $k = "$($_.array)|$($_.pool)"; $sz = $_.Value; $av = $meAvail[$k]
    [pscustomobject]@{ Array = "ME5 $($_.array)"; Pool = $_.pool; SizeTB = TB $sz; UsedTB = TB ($sz - $av); FreeTB = TB $av
        UsedPct = if ($sz) { [math]::Round(100 * ($sz - $av) / $sz) } else { '' }
        SnapshotsTB = TB $meSnap[$k]; VolumesProvisionedTB = TB $meVolSize[$k]; VolumesAllocatedTB = TB $meVolAlloc[$k]
        ThinOvercommit = if ($sz) { [math]::Round($meVolSize[$k] / $sz, 2) } else { '' }
        GrowthTB_period = if ($meGrowth.ContainsKey($k)) { TB $meGrowth[$k] } else { '' } }
})
$scSpace = Invoke-Prom 'max by (folder, type) (sc_disk_folder_space_bytes)'
$scFull = @{}; foreach ($x in (Invoke-Prom 'max by (folder) (sc_disk_folder_estimated_full_timestamp)')) { $scFull[$x.folder] = $x.Value }
$scGrowth = @{}; foreach ($x in (Invoke-Prom "max by (folder) (sc_disk_folder_space_bytes{type=`"used`"}) - max by (folder) (sc_disk_folder_space_bytes{type=`"used`"} offset ${GrowthDays}d)")) { $scGrowth[$x.folder] = $x.Value }
$poolRows += @($scSpace | Group-Object folder | ForEach-Object {
    $t = @{}; foreach ($x in $_.Group) { $t[$x.type] = $x.Value }
    $total = $t['used'] + $t['free']
    $full = $scFull[$_.Name]
    [pscustomobject]@{ Array = 'Compellent SCv3020'; Pool = $_.Name; SizeTB = TB $total; UsedTB = TB $t['used']; FreeTB = TB $t['free']
        UsedPct = if ($total) { [math]::Round(100 * $t['used'] / $total) } else { '' }
        SnapshotsTB = ''; VolumesProvisionedTB = TB $t['allocated']; VolumesAllocatedTB = ''
        ThinOvercommit = if ($total -and $t['allocated']) { [math]::Round($t['allocated'] / $total, 2) } else { '' }
        GrowthTB_period = if ($scGrowth.ContainsKey($_.Name)) { TB $scGrowth[$_.Name] } else { '' }
        EstimatedFull = if ($full -gt 0) { [DateTimeOffset]::FromUnixTimeSeconds([long]$full).ToString('yyyy-MM-dd') } else { '' } }
})
Save-Csv $poolRows 'san-pools'

$lat = @()
foreach ($spec in @(
        @('ME5 (port write response)', "max_over_time((max(me5_port_write_response_seconds))$R)", "quantile_over_time(0.95, (max(me5_port_write_response_seconds))$R)", "quantile_over_time(0.5, (max(me5_port_write_response_seconds))$R)"),
        @('Compellent (array write latency)', "max_over_time((max(sc_latency_seconds{op=`"write`"}))$R)", "quantile_over_time(0.95, (max(sc_latency_seconds{op=`"write`"}))$R)", "quantile_over_time(0.5, (max(sc_latency_seconds{op=`"write`"}))$R)"))) {
    $mx = Invoke-Prom $spec[1]; $p95 = Invoke-Prom $spec[2]; $p50 = Invoke-Prom $spec[3]
    $lat += [pscustomobject]@{ Array = $spec[0]
        MedianMs = if ($p50) { [math]::Round($p50[0].Value * 1000, 1) } else { '' }
        P95Ms = if ($p95) { [math]::Round($p95[0].Value * 1000, 1) } else { '' }
        PeakMs = if ($mx) { [math]::Round($mx[0].Value * 1000, 1) } else { '' } }
}
$volLat = @(Invoke-Prom "quantile_over_time(0.95, (max by (volume) (sc_volume_latency_seconds{op=`"write`"}))$R)" |
    Sort-Object Value -Descending | Select-Object -First 15 | ForEach-Object { [pscustomobject]@{ Volume = $_.volume; WriteP95Ms = [math]::Round($_.Value * 1000, 1) } })
Save-Csv $lat 'san-latency'; Save-Csv $volLat 'compellent-volume-latency'

# ------------------------------------------------------------------ 6. what else Prometheus has
try {
    $names = (Invoke-RestMethod -Uri "$base/label/__name__/values" -Headers $headers -TimeoutSec 60).data
    $rel = @($names | Where-Object { $_ -match '^(vmware_|me5_|sc_|windows_hyperv|windows_cs_|windows_memory_|server_)' })
    $rel | Set-Content (Join-Path $Out 'metric-names.txt') -Encoding UTF8
} catch { $rel = @(); $problems.Add("metric name list: $($_.Exception.Message)") }

# ------------------------------------------------------------------ summary
$md = @"
# VMware exit facts from Grafana ($Grafana)

Collected $(Get-Date -Format 'dd MMM yyyy HH:mm') by Get-GrafanaFacts.ps1 (read-only). History window: $Days days; VMware data actually covers **$coverDays days**.

## 1. VMware VMs by OS (OS from the server-estate collector)
$(ConvertTo-MdTable $famRows @('Cluster','Family','VMs','PoweredOn','vCPU_on','RamGB_on'))

Windows versions:
$(ConvertTo-MdTable $winVer @('OS','VMs','PoweredOn'))

Linux versions:
$(ConvertTo-MdTable $linVer @('OS','VMs','PoweredOn'))

OS names classed as 'other' (neither Windows nor a Linux name):
$(ConvertTo-MdTable $otherOs @('OS','VMs','PoweredOn','Examples'))

VMs with no OS match in the server estate (**$($noOs.Count)**): $((@($noOs | Select-Object -First 40).VM) -join ', ')

## 2. VMs already on Hyper-V
$(ConvertTo-MdTable $hvVms @('VM','HyperVHost','Power','OS'))

## 3. VMware headroom over $Days days (N1 = largest host in that cluster down)
$(ConvertTo-MdTable $headRows @('Cluster','Hosts','RamGB','RamUsedP95GB','RamUsedPeakGB','RamConfiguredOnGB','RamP95Pct_N1','RamPeakPct_N1','RamConfiguredPct_N1','CpuP95Pct_N1','CpuPeakPct_N1'))

RamConfiguredOnGB = RAM configured on running VMs: what Hyper-V needs with Dynamic Memory off (ESXi "used" includes cache and shares).

## 4. Hyper-V hosts (windows_exporter, matching '$HyperVHostPattern')
$(ConvertTo-MdTable $hvHosts @('Host','LogicalCPUs','RamGB','FreeNowGB','FreeLowest30dGB'))

$(if ($null -ne $hvStaging) { "**Staging room: about $hvStaging GB of RAM** at the busiest point of the period, keeping one node free for failover and 8 GB per host for Windows." } else { '_Fewer than two Hyper-V hosts matched; check -HyperVHostPattern against metric-names.txt / the instance label._' })

## 5. SAN pools
$(ConvertTo-MdTable $poolRows @('Array','Pool','SizeTB','UsedTB','FreeTB','UsedPct','SnapshotsTB','VolumesProvisionedTB','VolumesAllocatedTB','ThinOvercommit','GrowthTB_period','EstimatedFull'))

ThinOvercommit = volumes provisioned / pool size (over 1 means thin-provisioned beyond the physical pool). GrowthTB_period = change in used space over the last $GrowthDays days.

Write latency over $Days days:
$(ConvertTo-MdTable $lat @('Array','MedianMs','P95Ms','PeakMs'))

Compellent volumes with the highest p95 write latency:
$(ConvertTo-MdTable $volLat @('Volume','WriteP95Ms'))

## 6. Relevant metrics in Prometheus
$($rel.Count) names saved to metric-names.txt (vmware_, me5_, sc_, windows_hyperv*, windows_cs_/memory_, server_).

## Not in Grafana (use Get-VMwareExitFacts.ps1)
VM firmware (BIOS/UEFI), RDM disks, DRS rules and overrides, port groups and VLANs, VMware licences.

## Problems while collecting
$(if ($problems.Count) { ($problems | ForEach-Object { "- $_" }) -join "`n" } else { 'None.' })
"@
$md | Set-Content -Path (Join-Path $Out 'summary-grafana.md') -Encoding UTF8
Write-Host "`nDone. Send back: $(Join-Path $Out 'summary-grafana.md') (and metric-names.txt)" -ForegroundColor Green

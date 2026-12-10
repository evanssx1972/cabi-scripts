<#
.SYNOPSIS
  Read-only fact-find on HQ vCenter for the VMware exit decision (Hyper-V vs OpenShift).

.DESCRIPTION
  Answers the Kubernetes project's handover questions (10 Dec 2026):
    1 hosts (sockets, cores, RAM, age)    2 Windows/Linux VM split, total vCPU/RAM
    3 storage type, array and latency     4 headroom with one host down, hosts that can be freed
    5 K8s VM placement, rules, snapshots  6 licences and expiry       7 VLANs to stretch
  Covers EVERY cluster in vCenter by default (Tier 1 and Tier 2); headroom is worked out per cluster.
  CHANGES NOTHING in vCenter: only Get-* cmdlets and Get-Stat.
  Writes CSVs and summary.md to .\out\<yyyy-MM-dd_HHmm>\  (summary.md is what to send back).

.EXAMPLE
  cd C:\Scripts\vmware-exit
  .\Get-VMwareExitFacts.ps1                                   # all clusters
  .\Get-VMwareExitFacts.ps1 -Cluster 'Tier 1 Cluster','Tier 2 Cluster' -MasterPattern 'master'

.NOTES
  Needs PowerCLI (VMware.PowerCLI or VCF.PowerCLI) and a vCenter read-only account.
  Licence keys are masked in the output.
#>
[CmdletBinding()]
param(
    [string]$VCenter = 'hq-vcenter-01.cabi.org',
    [string[]]$Cluster = @(),                         # empty = every cluster in vCenter
    [string]$K8sPool = 'Kubernetes',
    [string]$MasterPattern = 'master',
    [string[]]$ExpectedRules = @('k8s-masters-separate', 'k8s-workers-a', 'k8s-workers-b'),
    [string]$OutRoot = '',                            # default: .\out next to this script
    [ValidateRange(5, 60)][int]$LatencyMinutes = 60,
    [ValidateRange(50, 100)][int]$MaxRamPct = 85      # fill level allowed on the hosts left after removing some
)

$ErrorActionPreference = 'Stop'
if (-not $OutRoot) {
    $here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    $OutRoot = Join-Path $here 'out'
}
if (-not (Get-Module -ListAvailable -Name VMware.VimAutomation.Core)) {
    throw 'PowerCLI not found. Install it with:  Install-Module VCF.PowerCLI -Scope CurrentUser -AllowClobber'
}
Import-Module VMware.VimAutomation.Core
Set-PowerCLIConfiguration -Scope Session -InvalidCertificateAction Ignore -Confirm:$false | Out-Null

$stamp = Get-Date -Format 'yyyy-MM-dd_HHmm'
$Out = Join-Path $OutRoot $stamp
New-Item -ItemType Directory -Path $Out -Force | Out-Null
$problems = [System.Collections.Generic.List[string]]::new()

function Save-Csv($rows, [string]$name) {
    if ($rows) { $rows | Export-Csv -Path (Join-Path $Out "$name.csv") -NoTypeInformation -Encoding UTF8 }
}
function Invoke-Section([string]$name, [scriptblock]$body) {
    Write-Host "  $name..." -ForegroundColor Cyan
    try { & $body }
    catch { $problems.Add("${name}: $($_.Exception.Message)"); Write-Warning "$name failed: $($_.Exception.Message)" }
}
function ConvertTo-MdTable($rows, [string[]]$cols) {
    if (-not $rows) { return '_none found_' }
    $head = '| ' + ($cols -join ' | ') + ' |'
    $sep = '|' + (($cols | ForEach-Object { '---' }) -join '|') + '|'
    $body = foreach ($r in $rows) { '| ' + (($cols | ForEach-Object { "$($r.$_)" -replace '\|', '/' }) -join ' | ') + ' |' }
    (@($head, $sep) + @($body)) -join "`n"
}
function Get-Items($table, [string]$key) {
    if ($key -and $table.ContainsKey($key)) { $table[$key] }
}
function Get-LatencyStats($entities, [string[]]$counters) {
    # realtime stats = 20-second samples, kept for one hour
    $n = [int]($LatencyMinutes * 3)
    Get-Stat -Entity $entities -Stat $counters -Realtime -MaxSamples $n -ErrorAction SilentlyContinue
}

Write-Host "Connecting to $VCenter (read-only queries only)..." -ForegroundColor Green
$vi = Connect-VIServer -Server $VCenter
try {
    # module-qualified: the Failover Clustering module has its own Get-Cluster
    $found = if ($Cluster.Count) { VMware.VimAutomation.Core\Get-Cluster -Name $Cluster } else { VMware.VimAutomation.Core\Get-Cluster }
    $clusters = @($found | Sort-Object Name)
    if (-not $clusters.Count) { throw 'No clusters found in vCenter.' }
    $clusterNames = @($clusters.Name)
    $vmhosts = @(Get-VMHost -Location $clusters | Sort-Object Name -Unique)
    $vms = @(Get-VM -Location $clusters | Sort-Object Id -Unique)
    $vmById = @{}; foreach ($v in $vms) { $vmById[$v.Id] = $v.Name }
    $clusterByHost = @{}; foreach ($h in $vmhosts) { $clusterByHost[$h.ExtensionData.MoRef.Value] = $h.Parent.Name }
    # hosts registered in vCenter but outside these clusters (standalone hosts) - listed so nothing is missed
    $otherHosts = @(Get-VMHost | Where-Object { $clusterNames -notcontains $_.Parent.Name } | ForEach-Object {
        [pscustomobject]@{ Host = $_.Name; Parent = $_.Parent.Name; VMs = @(Get-VM -Location $_).Count } })
    Write-Host "Found $($clusters.Count) cluster(s) [$($clusterNames -join ', ')], $($vmhosts.Count) hosts and $($vms.Count) VMs." -ForegroundColor Green
    if ($otherHosts.Count) { Write-Warning "$($otherHosts.Count) host(s) are outside these clusters - listed in summary.md, not counted." }

    # ------------------------------------------------------------------ 1. Hosts
    $hostRows = @(Invoke-Section 'Hosts' {
        foreach ($h in $vmhosts) {
            $hw = $h.ExtensionData.Hardware
            $sockets = [int]$hw.CpuInfo.NumCpuPackages
            $cores = [int]$hw.CpuInfo.NumCpuCores
            $cps = if ($sockets) { [int]($cores / $sockets) } else { 0 }
            $serial = $hw.SystemInfo.SerialNumber
            if (-not $serial) {
                $serial = ($hw.SystemInfo.OtherIdentifyingInfo | Where-Object { $_.IdentifierType.Key -eq 'ServiceTag' } |
                    Select-Object -First 1).IdentifierValue
            }
            $biosDate = ''
            if ($hw.BiosInfo.ReleaseDate) { $biosDate = $hw.BiosInfo.ReleaseDate.ToString('yyyy-MM-dd') }
            # Windows Server core licensing: at least 8 cores per CPU and 16 per server
            $winCores = [math]::Max(16, $sockets * [math]::Max(8, $cps))
            [pscustomobject]@{
                Cluster           = $h.Parent.Name
                Host              = $h.Name
                State             = "$($h.ConnectionState)"
                Vendor            = $h.Manufacturer
                Model             = $h.Model
                ServiceTag        = $serial
                BiosDate          = $biosDate
                CpuModel          = $h.ProcessorType
                Sockets           = $sockets
                CoresPerSocket    = $cps
                Cores             = $cores
                RamGB             = [math]::Round($h.MemoryTotalGB)
                RamUsedGB         = [math]::Round($h.MemoryUsageGB)
                CpuPct            = [math]::Round(100 * $h.CpuUsageMhz / [math]::Max(1, $h.CpuTotalMhz))
                CpuTotalMhz       = $h.CpuTotalMhz
                CpuUsedMhz        = $h.CpuUsageMhz
                ESXi              = "$($h.Version) ($($h.Build))"
                VMsOn             = @($vms | Where-Object { $_.VMHost.Name -eq $h.Name -and $_.PowerState -eq 'PoweredOn' }).Count
                WinDCCoreLicences = $winCores
                RedHatSocketPairs = [math]::Ceiling($sockets / 2)
            }
        }
    })
    Save-Csv $hostRows 'hosts'

    # ------------------------------------------------------------------ cluster settings
    $clRow = @(Invoke-Section 'Cluster settings' {
        foreach ($cl in $clusters) { [pscustomobject]@{
            Cluster            = $cl.Name
            HAEnabled          = $cl.HAEnabled
            HAAdmissionControl = $cl.HAAdmissionControlEnabled
            HAFailoverLevel    = $cl.HAFailoverLevel
            DrsEnabled         = $cl.DrsEnabled
            DrsLevel           = "$($cl.DrsAutomationLevel)"
            EVCMode            = $cl.EVCMode
        } }
    })
    Save-Csv $clRow 'cluster'

    # ------------------------------------------------------------------ 2. VMs
    $snapsByVm = @{}; $disksByVm = @{}; $netsByVm = @{}
    Invoke-Section 'Snapshots, disks and NICs' {
        foreach ($pair in @(@($snapsByVm, (Get-Snapshot -VM $vms -ErrorAction SilentlyContinue), 'VM'),
                            @($disksByVm, (Get-HardDisk -VM $vms -ErrorAction SilentlyContinue), 'Parent'),
                            @($netsByVm, (Get-NetworkAdapter -VM $vms -ErrorAction SilentlyContinue), 'Parent'))) {
            $table = $pair[0]
            foreach ($item in @($pair[1])) {
                if (-not $item) { continue }
                $k = $item.($pair[2]).Name
                if (-not $table.ContainsKey($k)) { $table[$k] = [System.Collections.Generic.List[object]]::new() }
                $table[$k].Add($item)
            }
        }
    }
    $vmRows = @(Invoke-Section 'VMs' {
        foreach ($v in $vms) {
            $cfg = $v.ExtensionData.Config; $g = $v.ExtensionData.Guest
            $os = if ($g.GuestFullName) { $g.GuestFullName } else { $cfg.GuestFullName }
            $fam = if ($g.GuestFamily) { $g.GuestFamily }
                   elseif ($cfg.GuestId -match '^win') { 'windowsGuest' }
                   elseif ($cfg.GuestId -match 'linux|rhel|centos|ubuntu|debian|sles|oracle|rocky|alma|photon|coreos') { 'linuxGuest' }
                   else { 'otherGuest' }
            $disks = @(Get-Items $disksByVm $v.Name)
            $snaps = @(Get-Items $snapsByVm $v.Name)
            $oldest = ''
            $first = $snaps | Where-Object { $_.Created } | Sort-Object Created | Select-Object -First 1
            if ($first) { $oldest = $first.Created.ToString('yyyy-MM-dd') }
            [pscustomobject]@{
                Cluster       = $v.VMHost.Parent.Name
                VM            = $v.Name
                Power         = "$($v.PowerState)"
                OSFamily      = $fam -replace 'Guest$', ''
                OS            = $os
                vCPU          = $v.NumCpu
                RamGB         = [math]::Round($v.MemoryGB, 1)
                ProvisionedGB = [math]::Round($v.ProvisionedSpaceGB)
                UsedGB        = [math]::Round($v.UsedSpaceGB)
                Disks         = $disks.Count
                RDM           = [bool]($disks | Where-Object { $_.DiskType -match 'Raw' })
                Firmware      = $cfg.Firmware                      # efi -> Hyper-V Gen 2; bios -> Gen 1 or MBR2GPT first
                HwVersion     = "$($v.HardwareVersion)"
                Tools         = "$($g.ToolsStatus)"
                Host          = $v.VMHost.Name
                ResourcePool  = $v.ResourcePool.Name
                Folder        = $v.Folder.Name
                Datastores    = (@($cfg.DatastoreUrl.Name) -join ';')
                Networks      = (@(Get-Items $netsByVm $v.Name | ForEach-Object { $_.NetworkName }) | Sort-Object -Unique) -join ';'
                Snapshots     = $snaps.Count
                OldestSnap    = $oldest
            }
        }
    })
    Save-Csv $vmRows 'vms'

    # ------------------------------------------------------------------ 3. Storage
    $dsRows = @(Invoke-Section 'Datastores' {
        $luns = @{}
        foreach ($l in @(Get-ScsiLun -VmHost $vmhosts -LunType disk -ErrorAction SilentlyContinue)) { $luns[$l.CanonicalName] = $l }
        $datastores = @($vmhosts | Get-Datastore | Sort-Object Name -Unique)

        $lat = @{}
        $stats = @(Get-LatencyStats $vmhosts @('datastore.totalReadLatency.average', 'datastore.totalWriteLatency.average'))
        foreach ($grp in ($stats | Group-Object { "$($_.Instance)|$($_.MetricId)" })) { $lat[$grp.Name] = $grp.Group.Value }

        foreach ($ds in $datastores) {
            $info = $ds.ExtensionData.Info
            $uuid = ($info.Url -split '/')[-2]
            $ext = @(); $arr = ''; $local = $false
            if ($ds.Type -eq 'VMFS') {
                $ext = @($info.Vmfs.Extent.DiskName)
                $arr = (@($ext | ForEach-Object { $l = $luns[$_]; if ($l) { "$($l.Vendor) $($l.Model)".Trim() } }) | Sort-Object -Unique) -join '; '
                $local = [bool]$info.Vmfs.Local
            }
            $backing = switch -Regex ($ds.Type) {
                '^VMFS$' { "VMFS $($info.Vmfs.MajorVersion) on $arr" }
                '^NFS' { "$($ds.Type) $($info.Nas.RemoteHost):$($info.Nas.RemotePath)" }
                'vsan' { 'vSAN' }
                default { $ds.Type }
            }
            $r = @($lat["$uuid|datastore.totalReadLatency.average"]); $w = @($lat["$uuid|datastore.totalWriteLatency.average"])
            [pscustomobject]@{
                Datastore     = $ds.Name
                Clusters      = (@($ds.ExtensionData.Host | ForEach-Object { $clusterByHost[$_.Key.Value] } | Where-Object { $_ }) | Sort-Object -Unique) -join ', '
                Type          = $ds.Type
                Backing       = $backing
                LocalDisk     = $local
                CapacityGB    = [math]::Round($ds.CapacityGB)
                FreeGB        = [math]::Round($ds.FreeSpaceGB)
                UsedPct       = [math]::Round(100 * (1 - $ds.FreeSpaceGB / [math]::Max(1, $ds.CapacityGB)))
                VMs           = @($vmRows | Where-Object { ($_.Datastores -split ';') -contains $ds.Name }).Count
                ReadLatAvgMs  = if ($r.Count) { [math]::Round(($r | Measure-Object -Average).Average, 1) } else { '' }
                WriteLatAvgMs = if ($w.Count) { [math]::Round(($w | Measure-Object -Average).Average, 1) } else { '' }
                WriteLatMaxMs = if ($w.Count) { ($w | Measure-Object -Maximum).Maximum } else { '' }
                LUNs          = $ext -join ';'
            }
        }
    })
    Save-Csv $dsRows 'datastores'

    # ------------------------------------------------------------------ 4. Headroom
    $on = @($vmRows | Where-Object Power -eq 'PoweredOn')
    function Get-Headroom([string]$label, $hRows, $vOn) {
        $capRam = ($hRows | Measure-Object RamGB -Sum).Sum
        $usedRam = ($hRows | Measure-Object RamUsedGB -Sum).Sum
        $cfgRam = [math]::Round(($vOn | Measure-Object RamGB -Sum).Sum)
        $capCores = ($hRows | Measure-Object Cores -Sum).Sum
        $vcpuOn = ($vOn | Measure-Object vCPU -Sum).Sum
        $capMhz = ($hRows | Measure-Object CpuTotalMhz -Sum).Sum
        $usedMhz = ($hRows | Measure-Object CpuUsedMhz -Sum).Sum
        $big = $hRows | Sort-Object RamGB, Cores -Descending | Select-Object -First 1
        $n1Ram = $capRam - $big.RamGB
        $n1Cores = $capCores - $big.Cores
        $n1Mhz = $capMhz - $big.CpuTotalMhz

        # How many hosts could be handed to Hyper-V (largest first, the cautious case) while the rest still
        # hold the configured RAM of every running VM at or under MaxRamPct. Hyper-V with Dynamic Memory off
        # needs the full configured RAM, so configured RAM - not ESXi "used" - is the number that matters later.
        $left = [System.Collections.Generic.List[object]]::new(); $hRows | Sort-Object RamGB -Descending | ForEach-Object { $left.Add($_) }
        $freeable = 0
        while ($left.Count -gt 2) {
            $rest = ($left | Select-Object -Skip 1 | Measure-Object RamGB -Sum).Sum
            if ($cfgRam -le $rest * $MaxRamPct / 100) { $left.RemoveAt(0); $freeable++ } else { break }
        }
        [pscustomobject]@{
            Cluster                 = $label
            Hosts                   = @($hRows).Count
            RamTotalGB              = $capRam
            RamUsedGB_ESXi          = $usedRam
            RamConfiguredRunningGB  = $cfgRam
            RamUsedPct_N            = [math]::Round(100 * $usedRam / [math]::Max(1, $capRam))
            RamUsedPct_N1           = [math]::Round(100 * $usedRam / [math]::Max(1, $n1Ram))
            RamConfiguredPct_N1     = [math]::Round(100 * $cfgRam / [math]::Max(1, $n1Ram))
            CpuUsedPct_N            = [math]::Round(100 * $usedMhz / [math]::Max(1, $capMhz))
            CpuUsedPct_N1           = [math]::Round(100 * $usedMhz / [math]::Max(1, $n1Mhz))
            vCpuPerCore_N           = [math]::Round($vcpuOn / [math]::Max(1, $capCores), 2)
            vCpuPerCore_N1          = [math]::Round($vcpuOn / [math]::Max(1, $n1Cores), 2)
            LargestHost             = $big.Host
            SurvivesOneHostDown     = ($usedRam -le $n1Ram * 0.95) -and ($usedMhz -le $n1Mhz * 0.9)
            HostsFreeableForHyperV  = $freeable
        }
    }
    # One host down only makes sense inside a cluster (VMs restart within their own cluster).
    # The 'All clusters' row is the whole estate as one pool: the size of the Hyper-V platform needed.
    $head = @(Invoke-Section 'Headroom' {
        foreach ($c in $clusterNames) {
            Get-Headroom $c @($hostRows | Where-Object Cluster -eq $c) @($on | Where-Object Cluster -eq $c)
        }
        if ($clusterNames.Count -gt 1) { Get-Headroom 'All clusters' $hostRows $on }
    })
    Save-Csv $head 'headroom'

    # ------------------------------------------------------------------ 5. Kubernetes VMs and rules
    $k8sRows = @(); $ruleRows = @(); $ruleCheck = @(); $hostRuleRows = @()
    Invoke-Section 'Kubernetes VMs' {
        $pool = @(Get-ResourcePool -Name $K8sPool -Location $clusters)
        if (-not $pool.Count) { throw "resource pool '$K8sPool' not found in any cluster" }
        $k8s = @(Get-VM -Location $pool | Sort-Object Name)
        $das = @{}; $drs = @{}
        foreach ($cl in $clusters) {
            $cx = $cl.ExtensionData.ConfigurationEx
            foreach ($c in @($cx.DasVmConfig)) { if ($c) { $das[$c.Key.Value] = $c.DasSettings.RestartPriority } }
            foreach ($c in @($cx.DrsVmConfig)) { if ($c) { $drs[$c.Key.Value] = "$($c.Behavior)$(if ($c.Enabled -eq $false) { ' (DRS off)' })" } }
        }

        $vlat = @{}
        $stats = @(Get-LatencyStats $k8s @('virtualDisk.totalWriteLatency.average', 'virtualDisk.totalReadLatency.average'))
        foreach ($grp in ($stats | Group-Object { "$($_.Entity.Name)|$($_.MetricId)" })) { $vlat[$grp.Name] = $grp.Group.Value }

        $script:k8sRows = foreach ($v in $k8s) {
            $mo = $v.ExtensionData.MoRef.Value
            $w = @($vlat["$($v.Name)|virtualDisk.totalWriteLatency.average"])
            [pscustomobject]@{
                Cluster         = $v.VMHost.Parent.Name
                VM              = $v.Name
                Role            = if ($v.Name -match $MasterPattern) { 'master' } else { 'worker' }
                Power           = "$($v.PowerState)"
                Host            = $v.VMHost.Name
                Datastore       = (@($v.ExtensionData.Config.DatastoreUrl.Name) -join ';')
                vCPU            = $v.NumCpu
                RamGB           = $v.MemoryGB
                DrsOverride     = if ($drs[$mo]) { $drs[$mo] } else { 'cluster default' }
                HARestart       = if ($das[$mo]) { $das[$mo] } else { 'cluster default' }
                MemReservedGB   = [math]::Round($v.ExtensionData.ResourceConfig.MemoryAllocation.Reservation / 1024, 1)
                BalloonedMB     = $v.ExtensionData.Summary.QuickStats.BalloonedMemory
                Snapshots       = @(Get-Items $snapsByVm $v.Name).Count
                WriteLatAvgMs   = if ($w.Count) { [math]::Round(($w | Measure-Object -Average).Average, 1) } else { '' }
                WriteLatMaxMs   = if ($w.Count) { ($w | Measure-Object -Maximum).Maximum } else { '' }
                Networks        = (@(Get-Items $netsByVm $v.Name | ForEach-Object { $_.NetworkName }) | Sort-Object -Unique) -join ';'
            }
        }
        $script:k8sRows = @($script:k8sRows)

        $script:ruleRows = @(Get-DrsRule -Cluster $clusters | ForEach-Object {
            [pscustomobject]@{
                Cluster = $_.Cluster.Name
                Rule    = $_.Name
                Enabled = $_.Enabled
                Type    = if ($_.KeepTogether) { 'keep together' } else { 'separate' }
                VMs     = (@($_.VMIds | ForEach-Object { $vmById[$_] }) -join ', ')
            }
        })
        $script:ruleCheck = foreach ($name in $ExpectedRules) {
            $r = $script:ruleRows | Where-Object Rule -eq $name | Select-Object -First 1
            [pscustomobject]@{ Rule = $name; Cluster = $r.Cluster; Status = if (-not $r) { 'MISSING' } elseif ($r.Enabled) { 'present, enabled' } else { 'present, DISABLED' } }
        }
        try {
            $script:hostRuleRows = @(Get-DrsVMHostRule -Cluster $clusters -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{ Cluster = $_.Cluster.Name; Rule = $_.Name; Enabled = $_.Enabled; Type = "$($_.Type)"; VMGroup = $_.VMGroup.Name; HostGroup = $_.VMHostGroup.Name }
            })
        } catch { }
    }
    Save-Csv $k8sRows 'k8s-vms'
    Save-Csv $ruleRows 'drs-rules'
    Save-Csv $hostRuleRows 'drs-vmhost-rules'

    # ------------------------------------------------------------------ 6. Licences
    $licRows = @(Invoke-Section 'Licences' {
        $lm = Get-View LicenseManager
        foreach ($l in @($lm.Licenses)) {
            if ($l.EditionKey -eq 'eval') { continue }
            $exp = ($l.Properties | Where-Object Key -eq 'expirationDate' | Select-Object -First 1).Value
            [pscustomobject]@{
                Name     = $l.Name
                Edition  = $l.EditionKey
                Unit     = $l.CostUnit
                Total    = $l.Total
                Used     = $l.Used
                Expires  = if ($exp) { ([datetime]$exp).ToString('yyyy-MM-dd') } else { 'none shown (perpetual or not recorded)' }
                Key      = ($l.LicenseKey -replace '^(.{5}).*(.{5})$', '$1-...-$2')
            }
        }
    })
    Save-Csv $licRows 'licences'

    # ------------------------------------------------------------------ 7. Networks
    $pgRows = @(Invoke-Section 'Port groups' {
        $rows = @(Get-VirtualPortGroup -VMHost $vmhosts -Standard -ErrorAction SilentlyContinue |
            Sort-Object Name -Unique | ForEach-Object {
                [pscustomobject]@{ PortGroup = $_.Name; Switch = "vSwitch $($_.VirtualSwitchName)"; VLAN = $_.VLanId } })
        try {
            Import-Module VMware.VimAutomation.Vds -ErrorAction Stop
            $rows += @(Get-VDPortgroup -VMHost $vmhosts -ErrorAction Stop | Sort-Object Name -Unique | ForEach-Object {
                [pscustomobject]@{ PortGroup = $_.Name; Switch = "VDS $($_.VDSwitch.Name)"; VLAN = "$($_.VlanConfiguration)" -replace '^VLAN\s*', '' } })
        } catch { }
        foreach ($r in $rows) {
            $r | Add-Member VMs (@($vmRows | Where-Object { ($_.Networks -split ';') -contains $r.PortGroup }).Count)
            $r | Add-Member K8sVMs (@($k8sRows | Where-Object { ($_.Networks -split ';') -contains $r.PortGroup }).Count)
        }
        $rows | Where-Object { $_.VMs -gt 0 } | Sort-Object VMs -Descending
    })
    Save-Csv $pgRows 'portgroups'

    # ------------------------------------------------------------------ summary.md
    function Get-FamilyRows($rows, [string]$label) {
        $rows | Group-Object OSFamily | Sort-Object Name | ForEach-Object {
        $g = $_.Group; $gOn = @($g | Where-Object Power -eq 'PoweredOn')
        [pscustomobject]@{
            Cluster = $label; Family = $_.Name; VMs = $g.Count; PoweredOn = $gOn.Count
            vCPU_on = ($gOn | Measure-Object vCPU -Sum).Sum; RamGB_on = [math]::Round(($gOn | Measure-Object RamGB -Sum).Sum)
            UsedDiskGB = ($g | Measure-Object UsedGB -Sum).Sum
        } }
    }
    $byFam = @(foreach ($c in $clusterNames) { Get-FamilyRows @($vmRows | Where-Object Cluster -eq $c) $c })
    if ($clusterNames.Count -gt 1) { $byFam += @(Get-FamilyRows $vmRows 'All clusters') }
    $licByCluster = @(foreach ($c in $clusterNames) {
        $hr = @($hostRows | Where-Object Cluster -eq $c)
        [pscustomobject]@{ Cluster = $c; Hosts = $hr.Count; Sockets = ($hr | Measure-Object Sockets -Sum).Sum; Cores = ($hr | Measure-Object Cores -Sum).Sum
            WinDCCoreLicences = ($hr | Measure-Object WinDCCoreLicences -Sum).Sum; RedHatSocketPairs = ($hr | Measure-Object RedHatSocketPairs -Sum).Sum }
    })
    $winVer = $vmRows | Where-Object OSFamily -eq 'windows' | Group-Object OS | Sort-Object Count -Descending |
        ForEach-Object { [pscustomobject]@{ OS = $_.Name; VMs = $_.Count } }
    $biosVms = @($vmRows | Where-Object { $_.Firmware -eq 'bios' -and $_.Power -eq 'PoweredOn' }).Count
    $rdmVms = @($vmRows | Where-Object RDM).Count
    $snapVms = @($vmRows | Where-Object Snapshots -gt 0)
    $masters = @($k8sRows | Where-Object Role -eq 'master')
    $masterHosts = @($masters.Host | Sort-Object -Unique).Count
    $winCoreTotal = ($hostRows | Measure-Object WinDCCoreLicences -Sum).Sum
    $rhPairs = ($hostRows | Measure-Object RedHatSocketPairs -Sum).Sum

    $md = @"
# VMware exit fact-find: $VCenter

Clusters covered: **$($clusterNames -join ', ')**

Collected $(Get-Date -Format 'dd MMM yyyy HH:mm') by Get-VMwareExitFacts.ps1 (read-only). Latency figures cover the last $LatencyMinutes minutes only; use Grafana for 30-day trends.

## 1. Hosts
$(ConvertTo-MdTable $hostRows @('Cluster','Host','State','Model','ServiceTag','BiosDate','CpuModel','Sockets','CoresPerSocket','Cores','RamGB','RamUsedGB','CpuPct','ESXi','VMsOn'))

Licence counts if these hosts are reused (Windows Server Datacenter: minimum 8 cores per CPU, 16 per host; Red Hat bare metal: per socket-pair):
$(ConvertTo-MdTable $licByCluster @('Cluster','Hosts','Sockets','Cores','WinDCCoreLicences','RedHatSocketPairs'))

Total: **$winCoreTotal** Windows Datacenter core licences, **$rhPairs** Red Hat socket-pairs.

Hosts in vCenter outside these clusters (not counted above):
$(ConvertTo-MdTable $otherHosts @('Host','Parent','VMs'))
BIOS date is a rough age guide; check warranty with the Dell service tag.

## 2. VMs by guest OS
$(ConvertTo-MdTable $byFam @('Cluster','Family','VMs','PoweredOn','vCPU_on','RamGB_on','UsedDiskGB'))

Windows versions:
$(ConvertTo-MdTable $winVer @('OS','VMs'))

Running VMs with BIOS firmware (Hyper-V Gen 1, or MBR2GPT before Gen 2): **$biosVms**. VMs with RDM disks: **$rdmVms**. VMs with snapshots: **$($snapVms.Count)**.

## 3. Storage
$(ConvertTo-MdTable $dsRows @('Datastore','Clusters','Type','Backing','LocalDisk','CapacityGB','FreeGB','UsedPct','VMs','ReadLatAvgMs','WriteLatAvgMs','WriteLatMaxMs'))

## 4. Headroom
$(ConvertTo-MdTable $head @('Cluster','Hosts','RamTotalGB','RamUsedGB_ESXi','RamConfiguredRunningGB','RamUsedPct_N1','RamConfiguredPct_N1','CpuUsedPct_N1','vCpuPerCore_N1','LargestHost','SurvivesOneHostDown','HostsFreeableForHyperV'))

N1 = with that cluster's largest host down (VMs fail over only within their own cluster). The 'All clusters' row treats the estate as one pool: roughly the Hyper-V capacity needed if both tiers land on one Hyper-V cluster. *Configured* RAM matters for Hyper-V because K8s VMs run with Dynamic Memory off and Hyper-V does not overcommit memory the way ESXi does.
HostsFreeableForHyperV = hosts that could leave VMware (largest first) while running VMs' configured RAM fits within $MaxRamPct% of the rest.

Cluster settings:
$(ConvertTo-MdTable $clRow @('Cluster','HAEnabled','HAAdmissionControl','HAFailoverLevel','DrsEnabled','DrsLevel','EVCMode'))

## 5. Kubernetes VMs (pool '$K8sPool')
$(ConvertTo-MdTable $k8sRows @('Cluster','VM','Role','Power','Host','Datastore','vCPU','RamGB','DrsOverride','HARestart','MemReservedGB','BalloonedMB','Snapshots','WriteLatAvgMs','WriteLatMaxMs'))

Masters spread over **$masterHosts** host(s) ($(if ($masters.Count -and $masterHosts -lt $masters.Count) { 'NOT fully separated' } else { 'separated' })). Etcd target: write latency under 10 ms.

Expected DRS rules:
$(ConvertTo-MdTable $ruleCheck @('Rule','Cluster','Status'))

All VM-VM rules (all clusters):
$(ConvertTo-MdTable $ruleRows @('Cluster','Rule','Enabled','Type','VMs'))

## 6. VMware licences
$(ConvertTo-MdTable $licRows @('Name','Edition','Unit','Total','Used','Expires'))

vCenter usually holds the licence, not the support contract. Confirm the support end date on the Broadcom portal.

## 7. Port groups in use (stretch these VLANs to Hyper-V)
$(ConvertTo-MdTable $pgRows @('PortGroup','Switch','VLAN','VMs','K8sVMs'))

## Problems while collecting
$(if ($problems.Count) { ($problems | ForEach-Object { "- $_" }) -join "`n" } else { 'None.' })
"@
    $md | Set-Content -Path (Join-Path $Out 'summary.md') -Encoding UTF8
    Write-Host "`nDone. Send back: $(Join-Path $Out 'summary.md')" -ForegroundColor Green
    Write-Host "Detail CSVs are in the same folder." -ForegroundColor Green
}
finally {
    Disconnect-VIServer -Server $vi -Confirm:$false -ErrorAction SilentlyContinue
}

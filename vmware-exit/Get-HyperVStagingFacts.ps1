<#
.SYNOPSIS
  Read-only fact-find on the Hyper-V POC hosts (HQ-HV1-01/02) for use as VMware-exit staging.

.DESCRIPTION
  Answers: how much can they take (CPU, RAM, CSV space), which SAN arrays they can see
  (ME5 / Compellent, iSCSI or FC, MPIO), what they already run, which VLANs their virtual
  switches carry, and the cluster/CSV/quorum setup. CHANGES NOTHING.
  Writes summary-hyperv.md and CSVs to .\out\hyperv_<yyyy-MM-dd_HHmm>\.

.EXAMPLE
  cd C:\Scripts\vmware-exit
  .\Get-HyperVStagingFacts.ps1
  .\Get-HyperVStagingFacts.ps1 -Hosts HQ-HV1-01,HQ-HV1-02

.NOTES
  Runs over WinRM (5985) with your logged-on account, which needs admin rights on the hosts.
#>
[CmdletBinding()]
param(
    [string[]]$Hosts = @('HQ-HV1-01', 'HQ-HV1-02'),
    [string]$OutRoot = ''                             # default: .\out next to this script
)
$ErrorActionPreference = 'Stop'
if (-not $OutRoot) {
    $here = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
    $OutRoot = Join-Path $here 'out'
}
$Out = Join-Path $OutRoot ('hyperv_' + (Get-Date -Format 'yyyy-MM-dd_HHmm'))
New-Item -ItemType Directory -Path $Out -Force | Out-Null
$problems = [System.Collections.Generic.List[string]]::new()

function ConvertTo-MdTable($rows, [string[]]$cols) {
    if (-not $rows) { return '_none found_' }
    $head = '| ' + ($cols -join ' | ') + ' |'
    $sep = '|' + (($cols | ForEach-Object { '---' }) -join '|') + '|'
    $body = foreach ($r in $rows) { '| ' + (($cols | ForEach-Object { "$($r.$_)" -replace '\|', '/' }) -join ' | ') + ' |' }
    (@($head, $sep) + @($body)) -join "`n"
}
function Save-Csv($rows, [string]$name) {
    if ($rows) { $rows | Export-Csv -Path (Join-Path $Out "$name.csv") -NoTypeInformation -Encoding UTF8 }
}

# ------------------------------------------------------------------ per host
$hostScript = {
    $cs = Get-CimInstance Win32_ComputerSystem
    $os = Get-CimInstance Win32_OperatingSystem
    $bios = Get-CimInstance Win32_BIOS
    $cpu = @(Get-CimInstance Win32_Processor)
    $vms = @(Get-VM)
    $on = @($vms | Where-Object State -eq 'Running')
    $iscsi = @(); try { $iscsi = @(Get-IscsiSession -ErrorAction Stop) } catch { }
    $fc = @(); try { $fc = @(Get-InitiatorPort -ErrorAction Stop | Where-Object ConnectionType -eq 'Fibre Channel') } catch { }
    $mpio = 'unknown'; try { $mpio = "$((Get-WindowsFeature Multipath-IO -ErrorAction Stop).InstallState)" } catch { }
    $dsm = @(); try { $dsm = @(Get-MSDSMSupportedHW -ErrorAction Stop | ForEach-Object { "$($_.VendorId) $($_.ProductId)".Trim() }) } catch { }

    [pscustomobject]@{
        Host            = $env:COMPUTERNAME
        Model           = $cs.Model
        ServiceTag      = $bios.SerialNumber
        BiosDate        = if ($bios.ReleaseDate) { $bios.ReleaseDate.ToString('yyyy-MM-dd') } else { '' }
        OS              = $os.Caption
        Build           = $os.BuildNumber
        CpuModel        = $cpu[0].Name.Trim()
        Sockets         = $cpu.Count
        Cores           = ($cpu | Measure-Object NumberOfCores -Sum).Sum
        RamGB           = [math]::Round($cs.TotalPhysicalMemory / 1GB)
        FreeRamGB       = [math]::Round($os.FreePhysicalMemory / 1MB)
        VMs             = $vms.Count
        VMsRunning      = $on.Count
        vCPURunning     = ($on | Measure-Object ProcessorCount -Sum).Sum
        RamAssignedGB   = [math]::Round(($on | Measure-Object MemoryAssigned -Sum).Sum / 1GB)
        MPIO            = $mpio
        MSDSMClaims     = $dsm -join '; '
        IscsiSessions   = @($iscsi | Where-Object IsConnected).Count
        IscsiTargets    = (@($iscsi.TargetNodeAddress) | Sort-Object -Unique) -join '; '
        FcPorts         = $fc.Count
        Disks           = @(Get-Disk | ForEach-Object { [pscustomobject]@{
                              Host = $env:COMPUTERNAME; Disk = $_.Number; Model = $_.FriendlyName; Bus = "$($_.BusType)"
                              SizeGB = [math]::Round($_.Size / 1GB); Clustered = $_.IsClustered; Status = "$($_.OperationalStatus)" } })
        Switches        = @(Get-VMSwitch | ForEach-Object { [pscustomobject]@{
                              Host = $env:COMPUTERNAME; Switch = $_.Name; Type = "$($_.SwitchType)"; Uplink = $_.NetAdapterInterfaceDescription } })
        VmList          = @($vms | ForEach-Object {
                              $vl = Get-VMNetworkAdapterVlan -VM $_ -ErrorAction SilentlyContinue | Select-Object -First 1
                              [pscustomobject]@{
                                  Host = $env:COMPUTERNAME; VM = $_.Name; State = "$($_.State)"; Gen = $_.Generation
                                  vCPU = $_.ProcessorCount; RamGB = [math]::Round($_.MemoryStartup / 1GB, 1); DynamicMem = $_.DynamicMemoryEnabled
                                  Clustered = $_.IsClustered; CpuCompat = $_.ProcessorCompatibilityForMigrationEnabled
                                  VLAN = if ($vl) { "$($vl.OperationMode) $($vl.AccessVlanId)" } else { '' }; Path = $_.Path } })
    } | ConvertTo-Json -Depth 5 -Compress
}

$hostRows = @(); $diskRows = @(); $swRows = @(); $vmRows = @()
foreach ($h in $Hosts) {
    Write-Host "  $h..." -ForegroundColor Cyan
    try {
        $r = Invoke-Command -ComputerName $h -ScriptBlock $hostScript | ConvertFrom-Json
        $diskRows += @($r.Disks); $swRows += @($r.Switches); $vmRows += @($r.VmList)
        $hostRows += ($r | Select-Object * -ExcludeProperty Disks, Switches, VmList)
    } catch { $problems.Add("${h}: $($_.Exception.Message)"); Write-Warning "$h failed: $($_.Exception.Message)" }
}
Save-Csv $hostRows 'hv-hosts'; Save-Csv $diskRows 'hv-disks'; Save-Csv $swRows 'hv-switches'; Save-Csv $vmRows 'hv-vms'

# ------------------------------------------------------------------ cluster, CSVs, quorum
$clu = $null; $csvRows = @(); $csvState = @()
Write-Host "  cluster..." -ForegroundColor Cyan
try {
    $clu = Invoke-Command -ComputerName $Hosts[0] -ScriptBlock {
        Import-Module FailoverClusters
        $c = Get-Cluster
        $q = Get-ClusterQuorum
        [pscustomobject]@{
            Cluster = $c.Name
            Nodes   = (@(Get-ClusterNode | ForEach-Object { "$($_.Name) ($($_.State))" }) -join ', ')
            Quorum  = "$($q.QuorumType) / $($q.QuorumResource.Name)"
            CSVs    = @(Get-ClusterSharedVolume | ForEach-Object {
                          $i = $_.SharedVolumeInfo | Select-Object -First 1; $p = $i.Partition
                          [pscustomobject]@{ CSV = $_.Name; Path = $i.FriendlyVolumeName; FileSystem = "$($p.FileSystem)"
                              SizeGB = [math]::Round($p.Size / 1GB); FreeGB = [math]::Round($p.FreeSpace / 1GB)
                              UsedPct = if ($p.Size) { [math]::Round(100 * (1 - $p.FreeSpace / $p.Size)) } else { '' }
                              Owner = $_.OwnerNode.Name; State = "$($_.State)" } })
            CsvState = @(Get-ClusterSharedVolumeState | ForEach-Object {
                          [pscustomobject]@{ CSV = $_.Name; Node = $_.Node; Access = "$($_.StateInfo)"; Reason = "$($_.FileSystemRedirectedIOReason)" } })
        } | ConvertTo-Json -Depth 5 -Compress
    } | ConvertFrom-Json
    $csvRows = @($clu.CSVs); $csvState = @($clu.CsvState)
} catch { $problems.Add("cluster: $($_.Exception.Message)"); Write-Warning "cluster failed: $($_.Exception.Message)" }
Save-Csv $csvRows 'hv-csvs'; Save-Csv $csvState 'hv-csv-state'

# ------------------------------------------------------------------ summary
$ram = ($hostRows | Measure-Object RamGB -Sum).Sum
$assigned = ($hostRows | Measure-Object RamAssignedGB -Sum).Sum
$big = ($hostRows | Measure-Object RamGB -Maximum).Maximum
# staging capacity keeping one node's worth free (so either node can fail) and ~8 GB per host for the parent partition
$stagingRam = [math]::Max(0, $ram - $big - 8 * $hostRows.Count - $assigned)
$csvFree = ($csvRows | Measure-Object FreeGB -Sum).Sum
$sanDisks = @($diskRows | Where-Object { $_.Model -match 'ME5|ME4|PowerVault|COMPELNT|Compellent' } |
    Group-Object Host, Model | ForEach-Object { [pscustomobject]@{ Host = $_.Group[0].Host; Array = $_.Group[0].Model; LUNs = $_.Count; TotalGB = ($_.Group | Measure-Object SizeGB -Sum).Sum } })
$redirected = @($csvState | Where-Object { $_.Access -and $_.Access -ne 'Direct' })

$md = @"
# Hyper-V staging fact-find: $($Hosts -join ', ')

Collected $(Get-Date -Format 'dd MMM yyyy HH:mm') by Get-HyperVStagingFacts.ps1 (read-only).

## Hosts
$(ConvertTo-MdTable $hostRows @('Host','Model','ServiceTag','BiosDate','OS','CpuModel','Sockets','Cores','RamGB','FreeRamGB','VMs','VMsRunning','vCPURunning','RamAssignedGB'))

**Staging room: about $stagingRam GB of RAM** for migrated VMs, keeping one node free for failover and 8 GB per host for Windows. CSV free space: **$csvFree GB**.

## SAN connectivity
$(ConvertTo-MdTable $hostRows @('Host','MPIO','MSDSMClaims','IscsiSessions','FcPorts','IscsiTargets'))

SAN LUNs each host can see:
$(ConvertTo-MdTable $sanDisks @('Host','Array','LUNs','TotalGB'))

All disks:
$(ConvertTo-MdTable $diskRows @('Host','Disk','Model','Bus','SizeGB','Clustered','Status'))

## Cluster
$(if ($clu) { "Cluster **$($clu.Cluster)**: nodes $($clu.Nodes). Quorum: $($clu.Quorum)." } else { '_not read_' })

Cluster Shared Volumes:
$(ConvertTo-MdTable $csvRows @('CSV','Path','FileSystem','SizeGB','FreeGB','UsedPct','Owner','State'))

CSV access per node ($($redirected.Count) not Direct; redirected I/O is slow, and ReFS on SAN-backed CSVs always runs redirected):
$(ConvertTo-MdTable $csvState @('CSV','Node','Access','Reason'))

## Virtual switches
$(ConvertTo-MdTable $swRows @('Host','Switch','Type','Uplink'))

## VMs already on these hosts
$(ConvertTo-MdTable $vmRows @('Host','VM','State','Gen','vCPU','RamGB','DynamicMem','Clustered','CpuCompat','VLAN'))

## Problems while collecting
$(if ($problems.Count) { ($problems | ForEach-Object { "- $_" }) -join "`n" } else { 'None.' })
"@
$md | Set-Content -Path (Join-Path $Out 'summary-hyperv.md') -Encoding UTF8
Write-Host "`nDone. Send back: $(Join-Path $Out 'summary-hyperv.md')" -ForegroundColor Green

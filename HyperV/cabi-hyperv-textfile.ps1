<#
  cabi-hyperv-textfile.ps1 - Hyper-V host, cluster, replication and checkpoint health for Prometheus,
  via the windows_exporter textfile collector. READ-ONLY (Get-* cmdlets and event log reads only).
  Runs every 5 minutes on each Hyper-V host as SYSTEM (scheduled task "CABI Hyper-V textfile",
  installed by Install-HyperVMonitoring.ps1). Writes C:\Program Files\windows_exporter\textfile_inputs\cabi_hyperv.prom
  Test by hand in an elevated PowerShell on a host:
      powershell -ExecutionPolicy Bypass -File C:\ProgramData\CABI\windows_exporter\cabi-hyperv-textfile.ps1 -Print
  Sections:
    vms          state, heartbeat, CPU, memory, uptime, clustered or not
    checkpoints  count and oldest per VM, and .avhdx disks left behind with no checkpoint (failed backup leftovers)
    replication  Hyper-V Replica state/health/mode/partner, last replication, frequency, missed/errors
    cluster      (only from the node that owns the core "Cluster Group", so each fact is reported once)
                 nodes, CSVs (state, free, redirected I/O), groups, failed resources, networks, quorum,
                 FailoverClustering errors/warnings in the last 15 minutes by event id
#>
param([switch]$Print, [string]$OutDir = 'C:\Program Files\windows_exporter\textfile_inputs')
$ErrorActionPreference = 'Stop'
$start = Get-Date
$me = $env:COMPUTERNAME
$L = [System.Collections.Generic.List[string]]::new()
function Esc([object]$v) { $s = "$v"; if ($s.Length -gt 150) { $s = $s.Substring(0, 150) }; $s -replace '\\', '\\' -replace '"', '\"' -replace "[\r\n\t]", ' ' }
function M([string]$name, [hashtable]$labels, $value) {
    if ($null -eq $value -or "$value" -eq '') { return }
    $lab = ($labels.GetEnumerator() | Sort-Object Name | ForEach-Object { '{0}="{1}"' -f $_.Name, (Esc $_.Value) }) -join ','
    $v = [double]$value
    $L.Add(('cabi_hyperv_{0}{{{1}}} {2}' -f $name, $lab, $v.ToString([System.Globalization.CultureInfo]::InvariantCulture)))
}
function Ts($d) { if ($d -and $d -is [datetime] -and $d.Year -gt 2000) { [int64](($d.ToUniversalTime() - [datetime]'1970-01-01').TotalSeconds) } else { 0 } }
$ok = @{}
function Section([string]$name, [scriptblock]$code) {
    try { & $code; $ok[$name] = 1 } catch { $ok[$name] = 0; Write-Warning "$name : $($_.Exception.Message)" }
}

$up = 1
try { Import-Module Hyper-V -ErrorAction Stop } catch { $up = 0; Write-Warning "Hyper-V module not available: $($_.Exception.Message)" }
$clustered = [bool](Get-Service clussvc -ErrorAction SilentlyContinue | Where-Object Status -eq 'Running')
$clusterName = ''
if ($clustered) { try { Import-Module FailoverClusters -ErrorAction Stop; $clusterName = (Get-Cluster).Name } catch { $clustered = $false } }
M 'host_info' @{ host = $me; cluster = $clusterName; role = $(if ($clustered) { 'cluster node' } else { 'standalone' });
                 os = (Get-CimInstance Win32_OperatingSystem).Caption } 1

if ($up) {
    $vms = @(Get-VM)

    Section 'vms' {
        M 'vms_total' @{ host = $me } $vms.Count
        foreach ($v in $vms) {
            $VL = @{ host = $me; vm = $v.Name }
            $running = "$($v.State)" -eq 'Running'
            M 'vm_info' ($VL + @{ state = "$($v.State)"; status = "$($v.Status)"; clustered = "$([bool]$v.IsClustered)"; generation = "$($v.Generation)"; version = "$($v.Version)" }) 1
            M 'vm_running' $VL $(if ($running) { 1 } else { 0 })
            M 'vm_clustered' $VL $(if ($v.IsClustered) { 1 } else { 0 })
            # Heartbeat: 1 = OK, 0 = lost/error while running, -1 = no integration services (NoContact) or VM off
            $hb = "$($v.Heartbeat)"
            $hbv = if (-not $running) { -1 } elseif ($hb -like 'Ok*') { 1 } elseif ($hb -in 'LostCommunication', 'Error', 'Paused') { 0 } else { -1 }
            M 'vm_heartbeat' ($VL + @{ status = $(if ($hb) { $hb } else { 'None' }) }) $hbv
            if ($running) {
                M 'vm_cpu_percent' $VL $v.CPUUsage
                M 'vm_memory_assigned_bytes' $VL $v.MemoryAssigned
                M 'vm_memory_demand_bytes' $VL $v.MemoryDemand
                M 'vm_uptime_seconds' $VL ([int64]$v.Uptime.TotalSeconds)
            }
        }
    }

    Section 'checkpoints' {
        $snaps = @($vms | Get-VMSnapshot -ErrorAction SilentlyContinue)
        M 'checkpoints_total' @{ host = $me } $snaps.Count
        foreach ($v in $vms) {
            $s = @($snaps | Where-Object VMId -eq $v.Id)
            M 'vm_checkpoints' @{ host = $me; vm = $v.Name } $s.Count
            if ($s.Count) {
                $old = $s | Sort-Object CreationTime | Select-Object -First 1
                M 'vm_checkpoint_oldest_timestamp' @{ host = $me; vm = $v.Name; name = $old.Name; type = "$($old.SnapshotType)" } (Ts $old.CreationTime)
            }
            # Disks still running on a differencing .avhdx with no checkpoint = merge did not happen (often a failed backup)
            $avhdx = @(Get-VMHardDiskDrive -VM $v -ErrorAction SilentlyContinue | Where-Object Path -match '\.avhdx?$')
            $orphan = if ($s.Count -eq 0) { $avhdx.Count } else { 0 }
            M 'vm_orphan_avhdx' @{ host = $me; vm = $v.Name } $orphan
        }
    }

    Section 'replication' {
        $reps = @(Get-VMReplication -ErrorAction SilentlyContinue)
        M 'replication_vms' @{ host = $me } $reps.Count
        try { $rs = Get-VMReplicationServer -ErrorAction Stop; M 'replica_server_enabled' @{ host = $me } $(if ($rs.ReplicationEnabled) { 1 } else { 0 }) } catch { }
        foreach ($r in $reps) {
            $partner = if ("$($r.Mode)" -eq 'Primary') { "$($r.ReplicaServer)" } else { "$($r.PrimaryServer)" }
            $RL = @{ host = $me; vm = $r.VMName; mode = "$($r.Mode)"; partner = ($partner -replace '\..*$', '') }
            $h = "$($r.Health)"
            M 'replication_health' ($RL + @{ health = $h; state = "$($r.State)" }) $(switch ($h) { 'Normal' { 2 } 'Warning' { 1 } 'Critical' { 0 } default { -1 } })
            M 'replication_ok' $RL $(if ($h -eq 'Normal' -and "$($r.State)" -in 'Replicating', 'WaitingForStartResynchronize') { 1 } else { 0 })
            M 'replication_frequency_seconds' $RL $r.FrequencySec
            M 'replication_last_timestamp' $RL (Ts $r.LastReplicationTime)
            try {
                $m = Measure-VMReplication -VMName $r.VMName -ErrorAction Stop
                M 'replication_missed' $RL $m.MissedReplicationCount
                M 'replication_successful' $RL $m.SuccessfulReplicationCount
                M 'replication_errors' $RL $m.ReplicationErrors
                M 'replication_pending_bytes' $RL $m.PendingReplicationSize
                M 'replication_avg_size_bytes' $RL $m.AverageReplicationSize
            } catch { }
        }
    }
}

if ($clustered) {
    # Report cluster-wide facts from one node only: the owner of the core "Cluster Group" (moves on failover)
    $coreOwner = "$((Get-ClusterGroup -Name 'Cluster Group').OwnerNode.Name)"
    M 'cluster_reporter' @{ host = $me; cluster = $clusterName } $(if ($coreOwner -eq $me) { 1 } else { 0 })
    if ($coreOwner -eq $me) {
        $C = @{ cluster = $clusterName }
        Section 'cluster' {
            foreach ($n in Get-ClusterNode) {
                M 'cluster_node_up' ($C + @{ node = $n.Name; state = "$($n.State)" }) $(if ("$($n.State)" -eq 'Up') { 1 } else { 0 })
            }
            foreach ($v in Get-ClusterSharedVolume) {
                $p = $v.SharedVolumeInfo.Partition
                $VL = $C + @{ csv = $v.Name; path = "$($v.SharedVolumeInfo.FriendlyVolumeName)" }
                M 'csv_online' ($VL + @{ state = "$($v.State)"; owner = "$($v.OwnerNode.Name)" }) $(if ("$($v.State)" -eq 'Online') { 1 } else { 0 })
                M 'csv_size_bytes' $VL $p.Size
                M 'csv_free_bytes' $VL $p.FreeSpace
                M 'csv_redirected' $VL $(if ($v.SharedVolumeInfo.RedirectedAccess) { 1 } else { 0 })
            }
            foreach ($g in Get-ClusterGroup) {
                M 'cluster_group_online' ($C + @{ group = $g.Name; type = "$($g.GroupType)"; owner = "$($g.OwnerNode.Name)"; state = "$($g.State)" }) $(switch ("$($g.State)") { 'Online' { 1 } 'Failed' { -1 } default { 0 } })
            }
            foreach ($r in Get-ClusterResource | Where-Object { "$($_.State)" -in 'Failed', 'OnlinePending', 'OfflinePending' }) {
                M 'cluster_resource_problem' ($C + @{ resource = $r.Name; type = "$($r.ResourceType)"; group = "$($r.OwnerGroup)"; state = "$($r.State)" }) 1
            }
            M 'cluster_resources_failed' $C @(Get-ClusterResource | Where-Object { "$($_.State)" -eq 'Failed' }).Count
            foreach ($n in Get-ClusterNetwork) {
                M 'cluster_network_up' ($C + @{ network = $n.Name; role = "$($n.Role)"; subnet = "$($n.Address)/$($n.AddressMask)"; state = "$($n.State)" }) $(if ("$($n.State)" -eq 'Up') { 1 } else { 0 })
            }
            foreach ($i in Get-ClusterNetworkInterface) {
                M 'cluster_netif_up' ($C + @{ node = "$($i.Node)"; network = "$($i.Network)"; adapter = "$($i.Adapter)"; state = "$($i.State)" }) $(if ("$($i.State)" -eq 'Up') { 1 } else { 0 })
            }
            $q = Get-ClusterQuorum
            $qr = "$($q.QuorumResource)"
            M 'cluster_quorum_info' ($C + @{ type = "$($q.QuorumType)"; witness = $qr }) 1
            if ($qr) { M 'cluster_witness_online' ($C + @{ witness = $qr }) $(if ("$((Get-ClusterResource -Name $qr).State)" -eq 'Online') { 1 } else { 0 }) }
        }
    }
    # FailoverClustering critical/error/warning events in the last 15 minutes on THIS node, counted by id (every node reports its own)
    Section 'cluster_events' {
        $since = (Get-Date).AddMinutes(-15)
        $cnt = @{}
        $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-FailoverClustering'; Level = 1, 2, 3; StartTime = $since } -ErrorAction SilentlyContinue)
        foreach ($e in $ev) { $k = "$($e.Id)|$($e.LevelDisplayName)|$(($e.Message -split '[.\r\n]')[0])"; $cnt[$k] = 1 + [int]$cnt[$k] }
        foreach ($k in $cnt.Keys) {
            $id, $lvl, $msg = $k -split '\|', 3
            M 'cluster_events_15m' @{ cluster = $clusterName; node = $me; id = $id; level = $lvl; message = $msg } $cnt[$k]
        }
        M 'cluster_events_15m_total' @{ cluster = $clusterName; node = $me } (($cnt.Values | Measure-Object -Sum).Sum + 0)
    }
}

foreach ($k in $ok.Keys) { M 'section_ok' @{ host = $me; section = $k } $ok[$k] }
M 'up' @{ host = $me } $up
M 'collector_duration_seconds' @{ host = $me } ([math]::Round(((Get-Date) - $start).TotalSeconds, 1))
M 'last_run_timestamp' @{ host = $me } (Ts (Get-Date))

$text = ($L -join "`n") + "`n"
if ($Print) { $text; exit }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$tmp = Join-Path $OutDir 'cabi_hyperv.prom.tmp'
[System.IO.File]::WriteAllText($tmp, $text, [System.Text.UTF8Encoding]::new($false))      # no BOM - the textfile collector rejects it
Move-Item -Force $tmp (Join-Path $OutDir 'cabi_hyperv.prom')

<#
.SYNOPSIS
  READ-ONLY fact-find before building the NOC Hyper-V tab. Changes nothing.
  Run from your PC as a domain admin:   cd C:\scripts\HyperV;  .\Get-HyperVMonitoringFacts.ps1
.DESCRIPTION
  Per host (HQ-HV1-01, HQ-HV1-02, AS-HV001, AS-HV002):
   - windows_exporter: installed? running? which collectors (is 'hyperv' on)? textfile folder?
   - VMs: count, state, heartbeat
   - Checkpoints: count and oldest
   - Replication: Hyper-V Replica (Get-VMReplication) and/or Veeam (services, *_replica VMs)
  Once, for the HQ cluster: cluster name, nodes, CSVs (state, free %), quorum, groups not online, last 24h cluster errors.
  Writes everything to C:\scripts\HyperV\facts-<time>.txt as well as the screen.
#>
param([string[]]$ComputerName = @('HQ-HV1-01', 'HQ-HV1-02', 'AS-HV001', 'AS-HV002'))
$ErrorActionPreference = 'Continue'
$out = Join-Path $PSScriptRoot ("facts-{0:yyyyMMdd-HHmm}.txt" -f (Get-Date).ToUniversalTime())
Start-Transcript -Path $out | Out-Null

foreach ($c in $ComputerName) {
    Write-Host "`n==================== $c ====================" -ForegroundColor Cyan
    if (-not (Test-WSMan -ComputerName $c -ErrorAction SilentlyContinue)) { Write-Host '  WinRM NOT reachable' -ForegroundColor Red; continue }
    Invoke-Command -ComputerName $c -ScriptBlock {
        # --- windows_exporter
        $key = 'HKLM:\SYSTEM\CurrentControlSet\Services\windows_exporter'
        if (Test-Path $key) {
            $ip = (Get-ItemProperty $key).ImagePath
            $svc = Get-Service windows_exporter
            "EXPORTER : $($svc.Status)  version $((Get-Item ($ip -replace '^\"?([^\"]+\.exe).*','$1') -ErrorAction SilentlyContinue).VersionInfo.ProductVersion)"
            "  cmdline: $ip"
            if ($ip -match '--config\.file[ =]"?([^"]+)"?') { "  config ($($Matches[1])):"; Get-Content $Matches[1] -ErrorAction SilentlyContinue | ForEach-Object { "    $_" } }
            $m = try { (Invoke-WebRequest -UseBasicParsing 'http://localhost:9182/metrics' -TimeoutSec 30).Content } catch { '' }
            "  hyperv series exposed : $(@(($m -split "`n") | Where-Object { $_ -match '^windows_hyperv_' }).Count)"
            "  textfile folder exists: $(Test-Path 'C:\Program Files\windows_exporter\textfile_inputs')"
        } else { 'EXPORTER : NOT INSTALLED' }

        # --- Hyper-V roles/services
        "OS       : $((Get-CimInstance Win32_OperatingSystem).Caption)"
        'SERVICES : ' + ((Get-Service vmms, clussvc, Veeam* -ErrorAction SilentlyContinue | ForEach-Object { "$($_.Name)=$($_.Status)" }) -join ', ')

        # --- VMs
        $vms = Get-VM -ErrorAction SilentlyContinue
        "VMS      : $(@($vms).Count) total, $(@($vms | Where-Object State -eq 'Running').Count) running"
        $vms | Sort-Object Name | Format-Table Name, State, Status, Heartbeat, ReplicationState, ReplicationHealth, ReplicationMode, @{n='GB';e={[math]::Round($_.MemoryAssigned/1GB,1)}} -AutoSize | Out-String -Width 220

        # --- Checkpoints
        $snaps = $vms | Get-VMSnapshot -ErrorAction SilentlyContinue
        "CHECKPOINTS: $(@($snaps).Count)"
        $snaps | Sort-Object CreationTime | Format-Table VMName, Name, SnapshotType, CreationTime, @{n='AgeDays';e={[int]((Get-Date) - $_.CreationTime).TotalDays}} -AutoSize | Out-String -Width 220

        # --- Hyper-V Replica
        $rep = Get-VMReplication -ErrorAction SilentlyContinue
        "HYPER-V REPLICA: $(@($rep).Count) VM(s)"
        $rep | Format-Table VMName, Mode, State, Health, PrimaryServer, ReplicaServer, LastReplicationTime, FrequencySec -AutoSize | Out-String -Width 220
        try { $rs = Get-VMReplicationServer; "  replica server enabled: $($rs.ReplicationEnabled)  auth: $($rs.AllowedAuthenticationType)" } catch { }

        # --- Veeam replicas (Veeam names them <vm>_replica)
        $vr = @($vms | Where-Object Name -match '_replica$')
        "VEEAM-STYLE *_replica VMs: $($vr.Count)  $(($vr.Name | Select-Object -First 10) -join ', ')"
    }
}

# --- HQ failover cluster (asked once, via the first HQ node)
Write-Host "`n==================== HQ CLUSTER ====================" -ForegroundColor Cyan
Invoke-Command -ComputerName $ComputerName[0] -ScriptBlock {
    Import-Module FailoverClusters -ErrorAction SilentlyContinue
    $cl = Get-Cluster -ErrorAction SilentlyContinue
    if (-not $cl) { 'No cluster found on this node'; return }
    "CLUSTER : $($cl.Name)"
    Get-ClusterNode | Format-Table Name, State, NodeWeight, DynamicWeight -AutoSize | Out-String
    (Get-ClusterQuorum | Format-List Cluster, QuorumResource, QuorumType | Out-String)
    'CSVs:'
    Get-ClusterSharedVolume | ForEach-Object {
        $p = $_.SharedVolumeInfo.Partition
        [pscustomobject]@{ Name = $_.Name; State = $_.State; Owner = $_.OwnerNode; SizeGB = [math]::Round($p.Size/1GB); FreePct = [math]::Round($p.PercentFree,1); Redirected = $_.SharedVolumeInfo.RedirectedAccess }
    } | Format-Table -AutoSize | Out-String
    'GROUPS / RESOURCES NOT ONLINE:'
    Get-ClusterGroup | Where-Object State -ne 'Online' | Format-Table Name, State, OwnerNode -AutoSize | Out-String
    Get-ClusterResource | Where-Object State -ne 'Online' | Format-Table Name, State, ResourceType, OwnerGroup -AutoSize | Out-String
    'CLUSTER NETWORKS:'
    Get-ClusterNetwork | Format-Table Name, State, Role -AutoSize | Out-String
    'CLUSTER ERRORS/WARNINGS last 24h (top 10):'
    Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-FailoverClustering/Operational', 'System'; ProviderName = 'Microsoft-Windows-FailoverClustering'; Level = 1, 2, 3; StartTime = (Get-Date).AddDays(-1) } -ErrorAction SilentlyContinue |
        Select-Object -First 10 TimeCreated, Id, LevelDisplayName, @{n='Msg';e={($_.Message -split "`n")[0]}} | Format-Table -AutoSize -Wrap | Out-String -Width 220
}
Stop-Transcript | Out-Null
Write-Host "`nSaved to $out" -ForegroundColor Green

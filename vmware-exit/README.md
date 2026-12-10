# VMware exit fact-find (Hyper-V vs OpenShift)

Answers the Kubernetes project's handover (10 Dec 2026). It is read-only and changes nothing in vCenter.

## Run it (from your PC)

```powershell
# once, if PowerCLI isn't installed
Install-Module VCF.PowerCLI -Scope CurrentUser        # or VMware.PowerCLI

cd C:\Scripts\vmware-exit
Unblock-File .\Get-VMwareExitFacts.ps1
.\Get-VMwareExitFacts.ps1                              # prompts for vCenter credentials
notepad (Get-ChildItem .\out | Sort-Object Name | Select-Object -Last 1 | Join-Path -ChildPath summary.md)
```

It covers **every cluster in vCenter** (Tier 1 and Tier 2) unless you name some.

Options: `-Cluster 'Tier 1 Cluster','Tier 2 Cluster' -K8sPool Kubernetes -MasterPattern master -LatencyMinutes 60 -MaxRamPct 85`

Output: `out\<date_time>\summary.md`, which is what to send back, plus CSVs (each row tagged with its cluster) for hosts, vms, datastores, headroom, k8s-vms, drs-rules, licences and portgroups. Licence keys are masked.

**What good looks like:** "Found 4 hosts and N VMs" followed by a cyan line per section, with no yellow warnings. Warnings are listed at the bottom of summary.md and the other sections still run.

## Easiest: from Grafana (no vCenter / WinRM / array logins)

```powershell
cd C:\Scripts\vmware-exit
.\Get-GrafanaFacts.ps1        # asks for a Grafana service account token (Viewer role is enough)
```

It uses Prometheus through the Grafana API (https://internal-grafana.cabi.org, data source PBFA97CFB590B2093). Output: `out\grafana_<date_time>\summary-grafana.md` plus `metric-names.txt`. It covers:
- every VMware VM with cluster, vCPU, RAM and its OS (from the server-estate collector);
- the Windows/Linux split;
- 30-day p95 and peak headroom per cluster, with the largest host down;
- free RAM on the Hyper-V hosts;
- ME5 pools and Compellent disk folders (size, used, thin overcommit, 30-day growth);
- 30-day SAN latency.
Grafana can't see VM firmware, RDM disks, DRS rules, VLANs or licences. Those need `Get-VMwareExitFacts.ps1`.

To make a token: Grafana → Administration → Users and access → Service accounts → Add (role Viewer) → Add service account token.

## Hyper-V staging hosts (HQ-HV1-01/02)

```powershell
cd C:\Scripts\vmware-exit
.\Get-HyperVStagingFacts.ps1          # WinRM to both hosts with your account (needs admin on them)
```

Output: `out\hyperv_<date_time>\summary-hyperv.md`. It covers spare RAM for staging, CSV space, which SAN arrays and LUNs each host sees (ME5 / Compellent, iSCSI / FC, MPIO), CSV access mode, switches and VLANs, and the VMs already there. Read-only.

## 30-day trends from Grafana (Explore → Prometheus)

The script's latency numbers cover the last hour only. Use these for the trends the handover asks for. They depend on Prometheus retention being at least 30 days.

```promql
# p95 CPU % per host, 30 days
quantile_over_time(0.95, (100 * max by (host_name) (vmware_host_cpu_usage) / max by (host_name) (vmware_host_cpu_max))[30d:1h])

# p95 memory % per host, 30 days
quantile_over_time(0.95, (100 * max by (host_name) (vmware_host_memory_usage) / max by (host_name) (vmware_host_memory_max))[30d:1h])

# worst memory % per cluster with that cluster's largest host down, 30 days
max_over_time((100 * sum by (cluster_name) (max by (cluster_name, host_name) (vmware_host_memory_usage))
  / (sum by (cluster_name) (max by (cluster_name, host_name) (vmware_host_memory_max))
     - max by (cluster_name) (max by (cluster_name, host_name) (vmware_host_memory_max))))[30d:1h])

# K8s master disk latency, 30-day max (ms), if the exporter publishes this metric
max_over_time(max by (vm_name) (vmware_vm_disk_maxTotalLatency_latest{vm_name=~".*master.*"})[30d:])
```

# VMware exit facts from Grafana (https://internal-grafana.cabi.org)

Collected 10 Dec 2026 22:24 by Get-GrafanaFacts.ps1 (read-only). History window: 30 days; VMware data actually covers **12.2 days**.

## 1. VMware VMs by OS (OS from the server-estate collector)
| Cluster | Family | VMs | PoweredOn | vCPU_on | RamGB_on |
|---|---|---|---|---|---|
| Tier 1 Cluster | linux | 8 | 8 | 40 | 264 |
| Tier 1 Cluster | other | 22 | 13 | 67 | 218 |
| Tier 1 Cluster | unknown | 2 | 1 | 2 | 8 |
| Tier 1 Cluster | windows | 20 | 18 | 52 | 405 |
| Tier 2 Cluster | linux | 2 | 2 | 8 | 48 |
| Tier 2 Cluster | other | 12 | 7 | 27 | 208 |
| Tier 2 Cluster | unknown | 1 | 0 |  | 0 |
| Tier 2 Cluster | windows | 37 | 27 | 72 | 497 |
| All clusters | linux | 10 | 10 | 48 | 312 |
| All clusters | other | 34 | 20 | 94 | 426 |
| All clusters | unknown | 3 | 1 | 2 | 8 |
| All clusters | windows | 57 | 45 | 124 | 902 |

Windows versions:
| OS | VMs | PoweredOn |
|---|---|---|
| Windows Server 2019 | 21 | 19 |
| Windows Server 2016 | 16 | 11 |
| Windows Server 2022 | 12 | 9 |
| Windows Server 2025 | 7 | 6 |
| Windows Server 2008 | 1 | 0 |

Linux versions:
| OS | VMs | PoweredOn |
|---|---|---|
| Linux | 10 | 10 |

VMs with no OS match in the server estate (**3**): HQ-WIN10-VM3 (TO DELETE SE), Innodata-indx, HQ-WIN10-1 (TO DELETE)

## 2. VMs already on Hyper-V
| VM | HyperVHost | Power | OS |
|---|---|---|---|
| AS-DARCA | Microsoft Hyper-V |  | Windows Server 2022 |
| AS-DC003 | Microsoft Hyper-V |  | Windows Server 2025 |
| AS-PRINT | Microsoft Hyper-V |  | Windows Server 2025 |
| CABICH-FS01 | Microsoft Hyper-V |  | Windows Server 2019 |
| CABIKE-FINANCE | Microsoft Hyper-V |  | Windows Server 2019 |
| CABIKE-PRINT | Microsoft Hyper-V |  | Windows Server 2019 |
| CABIPK-FS1 | Microsoft Hyper-V |  | Windows Server 2022 |
| CH-APP01 | Microsoft Hyper-V |  | Windows Server 2019 |
| CH-DC2 | Microsoft Hyper-V |  | Windows Server 2019 |
| HQ-RDG-AZURE-1 | Microsoft Hyper-V |  | Windows Server 2025 |
| IN-DC001 | Microsoft Hyper-V |  | Windows Server 2019 |
| IN-PRINTSERVER | Microsoft Hyper-V |  | Windows Server 2019 |
| KE-DC001 | Microsoft Hyper-V |  | Windows Server 2019 |
| KE-FS001 | Microsoft Hyper-V |  | Windows Server 2019 |
| PK-DC002 | Microsoft Hyper-V |  | Windows Server 2022 |
| UK-SQL1 | Microsoft Hyper-V |  | Windows Server 2019 |

## 3. VMware headroom over 30 days (N1 = largest host in that cluster down)
| Cluster | Hosts | RamGB | RamUsedP95GB | RamUsedPeakGB | RamConfiguredOnGB | RamP95Pct_N1 | RamPeakPct_N1 | RamConfiguredPct_N1 | CpuP95Pct_N1 | CpuPeakPct_N1 |
|---|---|---|---|---|---|---|---|---|---|---|
| Tier 1 Cluster | 4 | 1022 | 776 | 780 | 895 | 101 | 102 | 117 | 57 | 64 |
| Tier 2 Cluster | 4 | 1023 | 683 | 687 | 754 | 89 | 89 | 98 | 64 | 74 |

RamConfiguredOnGB = RAM configured on running VMs: what Hyper-V needs with Dynamic Memory off (ESXi "used" includes cache and shares).

## 4. Hyper-V hosts (windows_exporter, matching '(?i)hq-hv')
| Host | LogicalCPUs | RamGB | FreeNowGB | FreeLowest30dGB |
|---|---|---|---|---|
| hq-hv1-01 |  | 512 | 165 | 163 |
| hq-hv1-02 |  | 512 | 494 | 331 |

**Staging room: about 0 GB of RAM** at the busiest point of the period, keeping one node free for failover and 8 GB per host for Windows.

## 5. SAN pools
| Array | Pool | SizeTB | UsedTB | FreeTB | UsedPct | SnapshotsTB | VolumesProvisionedTB | VolumesAllocatedTB | ThinOvercommit | GrowthTB_period | EstimatedFull |
|---|---|---|---|---|---|---|---|---|---|---|---|
| ME5 hq-me5 | A | 3.5 | 1.8 | 1.7 | 52 | 0.2 | 9.1 | 3.3 | 2.62 |  |  |
| ME5 hq-me5 | B | 58.1 | 38.5 | 19.6 | 66 | 6.2 | 530.3 | 195.6 | 9.13 |  |  |
| Compellent SCv3020 | Assigned | 132.7 | 64.6 | 68.1 | 49 |  | 83.8 |  | 0.63 |  |  |
| Compellent SCv3020 | Unassigned | 0 | 0 | 0 |  |  | 0 |  |  |  |  |

ThinOvercommit = volumes provisioned / pool size (over 1 means thin-provisioned beyond the physical pool). GrowthTB_period = change in used space over the last 30 days.

Write latency over 30 days:
| Array | MedianMs | P95Ms | PeakMs |
|---|---|---|---|
| ME5 (port write response) | 9.8 | 24.8 | 70 |
| Compellent (array write latency) | 4.4 | 8.1 | 20.1 |

Compellent volumes with the highest p95 write latency:
| Volume | WriteP95Ms |
|---|---|
| HQ-SC-K8-NOD-04 | 28 |
| HQ-SC-K8-NOD-03 | 11 |
| HQ-SC-Vol-02 | 5.2 |
| HQ-SC-Vol-06 | 4.9 |
| HQ-SC-K8-NOD-02 | 4.9 |
| HQ-SC-Vol-03 | 4.4 |
| HQ-SC-Vol-01 | 2.2 |
| WIN-Vol1 | 2.1 |
| HQ-SC-K8-NOD-01 | 2 |
| HQ-SC-DEV-01 | 1.3 |
| HQ-SC-DEV-05 | 1.1 |
| HQ-SC-DEV-03 | 1.1 |
| HQ-SC-K8-MST-01 | 1 |
| HQ-SC-DEV-06 | 0.7 |
| HQ-SC-Vol-04 | 0.5 |

## 6. Relevant metrics in Prometheus
211 names saved to metric-names.txt (vmware_, me5_, sc_, windows_hyperv*, windows_cs_/memory_, server_).

## Not in Grafana (use Get-VMwareExitFacts.ps1)
VM firmware (BIOS/UEFI), RDM disks, DRS rules and overrides, port groups and VLANs, VMware licences.

## Problems while collecting
- query failed: max by (array, pool) (me5_pool_size_bytes - me5_pool_available_bytes) - max by (array, pool) ((me5_pool_size_bytes - me5_pool_available_bytes) offset 30d) :: Response status code does not indicate success: 400 (Bad Request).

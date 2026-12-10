# Hyper-V staging fact-find: HQ-HV1-01, HQ-HV1-02

Collected 10 Dec 2026 22:31 by Get-HyperVStagingFacts.ps1 (read-only).

## Hosts
| Host | Model | ServiceTag | BiosDate | OS | CpuModel | Sockets | Cores | RamGB | FreeRamGB | VMs | VMsRunning | vCPURunning | RamAssignedGB |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| HQ-HV1-01 | PowerEdge R740 | 94L0603 | 2026-03-25 | Microsoft Windows Server 2025 Standard | Intel(R) Xeon(R) Gold 6152 CPU @ 2.10GHz | 2 | 44 | 512 | 165 | 11 | 8 | 264 | 326 |
| HQ-HV1-02 | PowerEdge R740 | 897SYQ2 | 2025-03-27 | Microsoft Windows Server 2025 Datacenter | Intel(R) Xeon(R) Gold 6152 CPU @ 2.10GHz | 2 | 44 | 512 | 494 | 2 | 0 |  | 0 |

**Staging room: about 170 GB of RAM** for migrated VMs, keeping one node free for failover and 8 GB per host for Windows. CSV free space: **1932 GB**.

## SAN connectivity
| Host | MPIO | MSDSMClaims | IscsiSessions | FcPorts | IscsiTargets |
|---|---|---|---|---|---|
| HQ-HV1-01 | Available |  | 4 | 0 | iqn.2002-03.com.compellent:5000d310045dd42e; iqn.2002-03.com.compellent:5000d310045dd42f; iqn.2002-03.com.compellent:5000d310045dd430; iqn.2002-03.com.compellent:5000d310045dd431 |
| HQ-HV1-02 | Installed | Vendor 8 Product       16 | 4 | 0 | iqn.2002-03.com.compellent:5000d310045dd42e; iqn.2002-03.com.compellent:5000d310045dd42f; iqn.2002-03.com.compellent:5000d310045dd430; iqn.2002-03.com.compellent:5000d310045dd431 |

SAN LUNs each host can see:
| Host | Array | LUNs | TotalGB |
|---|---|---|---|
| HQ-HV1-01 | COMPELNT Compellent Vol | 2 | 5620 |
| HQ-HV1-02 | COMPELNT Compellent Vol | 2 | 5620 |

All disks:
| Host | Disk | Model | Bus | SizeGB | Clustered | Status |
|---|---|---|---|---|---|---|
| HQ-HV1-01 | 1 | DELLBOSS VD | SATA | 224 | False | Online |
| HQ-HV1-01 | 0 | DELL PERC H730P Adp | RAID | 11175 | False | Online |
| HQ-HV1-01 | 2 | COMPELNT Compellent Vol | iSCSI | 5120 | True | Online |
| HQ-HV1-01 | 3 | COMPELNT Compellent Vol | iSCSI | 500 | True | Online |
| HQ-HV1-02 | 1 | DELLBOSS VD | SATA | 238 | False | Online |
| HQ-HV1-02 | 0 | DELL PERC H730P Adp | RAID | 4655 | False | Online |
| HQ-HV1-02 | 3 | COMPELNT Compellent Vol | iSCSI | 5120 | True | Online |
| HQ-HV1-02 | 2 | COMPELNT Compellent Vol | iSCSI | 500 | True | Online |

## Cluster
Cluster **HVCluster**: nodes HQ-HV1-01 (Up), HQ-HV1-02 (Up). Quorum: Majority / Cluster Disk 2.

Cluster Shared Volumes:
| CSV | Path | FileSystem | SizeGB | FreeGB | UsedPct | Owner | State |
|---|---|---|---|---|---|---|---|
| Cluster Disk 1 | C:\ClusterStorage\Volume1 | CSVFS | 5120 | 1932 | 62 | HQ-HV1-01 | Online |

CSV access per node (0 not Direct; redirected I/O is slow, and ReFS on SAN-backed CSVs always runs redirected):
| CSV | Node | Access | Reason |
|---|---|---|---|
| Cluster Disk 1 | HQ-HV1-02 | Direct | NotFileSystemRedirected |
| Cluster Disk 1 | HQ-HV1-01 | Direct | NotFileSystemRedirected |

## Virtual switches
| Host | Switch | Type | Uplink |
|---|---|---|---|
| HQ-HV1-01 | External-vSwitch01 | External | Intel(R) Ethernet 10G X710 rNDC |
| HQ-HV1-02 | 1Gbs Switch | External | Intel(R) Gigabit 4P X710/I350 rNDC #2 |
| HQ-HV1-02 | External-vSwitch01 | External | Intel(R) Ethernet Controller X710 for 10GbE SFP+ |

## VMs already on these hosts
| Host | VM | State | Gen | vCPU | RamGB | DynamicMem | Clustered | CpuCompat | VLAN |
|---|---|---|---|---|---|---|---|---|---|
| HQ-HV1-01 | HQ-BI01-VM | Running | 2 | 44 | 62.5 | False | True |  | Access 4 |
| HQ-HV1-01 | HQ-BMS1 | Running | 2 | 12 | 23.4 | False | True |  | Access 8 |
| HQ-HV1-01 | HQ-RDG-AZURE-1 | Off | 2 | 44 | 11.7 | False | False |  | Access 6 |
| HQ-HV1-01 | HQ-SVR25-HV1 | Running | 2 | 6 | 15.6 | False | True |  | Access 6 |
| HQ-HV1-01 | HQ-WIN11-1 | Off | 2 | 44 | 78.1 | False | True |  | Untagged 0 |
| HQ-HV1-01 | HQ-WIN11-2 | Running | 2 | 88 | 48.8 | False | True |  | Untagged 0 |
| HQ-HV1-01 | HQ-WIN11-3 | Running | 2 | 44 | 7.8 | False | True |  | Untagged 0 |
| HQ-HV1-01 | HQ-WIN11-SSD | Running | 2 | 22 | 125 | False | False |  | Untagged 0 |
| HQ-HV1-01 | HQ-WIN-TEST01 | Off | 2 | 44 | 11.7 | False | True |  | Untagged 0 |
| HQ-HV1-01 | HQ-ZABBIX | Running | 2 | 44 | 11.7 | False | False |  | Untagged 0 |
| HQ-HV1-01 | UK-SQL1 | Running | 1 | 4 | 31.2 | False | False |  | Untagged 0 |
| HQ-HV1-02 | dataprep01 | Off | 2 | 12 | 32 | False | False |  | Untagged 0 |
| HQ-HV1-02 | HQ-FIN-01 | Off | 2 | 44 | 40 | False | False |  | Untagged 0 |

## Problems while collecting
None.

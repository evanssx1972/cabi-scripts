# VMware exit fact-find: hq-vcenter-01.cabi.org

Clusters covered: **Tier 1 Cluster, Tier 2 Cluster**

Collected 10 Dec 2026 22:44 by Get-VMwareExitFacts.ps1 (read-only). Latency figures cover the last 60 minutes only; use Grafana for 30-day trends.

## 1. Hosts
| Cluster | Host | State | Model | ServiceTag | BiosDate | CpuModel | Sockets | CoresPerSocket | Cores | RamGB | RamUsedGB | CpuPct | ESXi | VMsOn |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Tier 1 Cluster | hq-esxi1.cabi.org | Connected | PowerEdge FC640 | GYKG833 | 2020-01-14 | Intel(R) Xeon(R) Gold 6234 CPU @ 3.30GHz | 2 | 8 | 16 | 256 | 224 | 27 | 8.0.3 (25067014) | 12 |
| Tier 1 Cluster | hq-esxi2.cabi.org | Connected | PowerEdge FC640 | HYKG833 | 2020-01-14 | Intel(R) Xeon(R) Gold 6234 CPU @ 3.30GHz | 2 | 8 | 16 | 256 | 221 | 30 | 8.0.3 (25067014) | 13 |
| Tier 1 Cluster | hq-esxi3.cabi.org | Connected | PowerEdge FC640 | JYKG833 | 2020-01-14 | Intel(R) Xeon(R) Gold 6234 CPU @ 3.30GHz | 2 | 8 | 16 | 256 | 122 | 65 | 8.0.3 (25067014) | 7 |
| Tier 2 Cluster | hq-esxi4.cabi.org | Connected | PowerEdge FC640 | 831N2S2 | 2018-07-31 | Intel(R) Xeon(R) Silver 4110 CPU @ 2.10GHz | 2 | 8 | 16 | 256 | 135 | 43 | 8.0.3 (24022510) | 9 |
| Tier 1 Cluster | hq-esxi5.cabi.org | Connected | PowerEdge FC640 | GB2FLK3 | 2021-07-12 | Intel(R) Xeon(R) Gold 6234 CPU @ 3.30GHz | 2 | 8 | 16 | 256 | 181 | 19 | 8.0.3 (25067014) | 9 |
| Tier 2 Cluster | hq-esxi6.cabi.org | Connected | PowerEdge FC630 | 317ZBB2 | 2015-10-26 | Intel(R) Xeon(R) CPU E5-2630 v3 @ 2.40GHz | 2 | 8 | 16 | 256 | 133 | 33 | 8.0.3 (25067014) | 9 |
| Tier 2 Cluster | hq-esxi7.cabi.org | Connected | PowerEdge FC630 | 317WBB2 | 2015-10-26 | Intel(R) Xeon(R) CPU E5-2630 v3 @ 2.40GHz | 2 | 8 | 16 | 256 | 162 | 44 | 8.0.3 (24022510) | 12 |
| Tier 2 Cluster | hq-esxi8.cabi.org | Connected | PowerEdge FC630 | 3170CB2 | 2015-10-26 | Intel(R) Xeon(R) CPU E5-2630 v3 @ 2.40GHz | 2 | 8 | 16 | 256 | 183 | 29 | 8.0.3 (25067014) | 7 |

Licence counts if these hosts are reused (Windows Server Datacenter: minimum 8 cores per CPU, 16 per host; Red Hat bare metal: per socket-pair):
| Cluster | Hosts | Sockets | Cores | WinDCCoreLicences | RedHatSocketPairs |
|---|---|---|---|---|---|
| Tier 1 Cluster | 4 | 8 | 64 | 64 | 4 |
| Tier 2 Cluster | 4 | 8 | 64 | 64 | 4 |

Total: **128** Windows Datacenter core licences, **8** Red Hat socket-pairs.

Hosts in vCenter outside these clusters (not counted above):
_none found_
BIOS date is a rough age guide; check warranty with the Dell service tag.

## 2. VMs by guest OS
| Cluster | Family | VMs | PoweredOn | vCPU_on | RamGB_on | UsedDiskGB |
|---|---|---|---|---|---|---|
| Tier 1 Cluster | linux | 23 | 22 | 108 | 482 | 24370 |
| Tier 1 Cluster | windows | 30 | 19 | 54 | 413 | 19235 |
| Tier 2 Cluster | linux | 11 | 8 | 30 | 224 | 11227 |
| Tier 2 Cluster | otherGuestFamily | 1 | 1 | 4 | 16 | 520 |
| Tier 2 Cluster | windows | 41 | 28 | 74 | 513 | 47281 |
| All clusters | linux | 34 | 30 | 138 | 707 | 35597 |
| All clusters | otherGuestFamily | 1 | 1 | 4 | 16 | 520 |
| All clusters | windows | 71 | 47 | 128 | 926 | 66516 |

Windows versions:
| OS | VMs |
|---|---|
| Microsoft Windows Server 2019 (64-bit) | 21 |
| Microsoft Windows Server 2016 (64-bit) | 15 |
| Microsoft Windows Server 2022 (64-bit) | 13 |
| Microsoft Windows Server 2025 (64-bit) | 7 |
| Microsoft Windows Server 2016 or later (64-bit) | 5 |
| Microsoft Windows 10 (64-bit) | 4 |
| Microsoft Windows Server 2008 R2 (64-bit) | 2 |
| Microsoft Windows Server 2012 (64-bit) | 2 |
| Microsoft Windows 7 (64-bit) | 1 |
| Microsoft Windows 8.x (64-bit) | 1 |

Running VMs with BIOS firmware (Hyper-V Gen 1, or MBR2GPT before Gen 2): **36**. VMs with RDM disks: **0**. VMs with snapshots: **0**.

## 3. Storage
| Datastore | Clusters | Type | Backing | LocalDisk | CapacityGB | FreeGB | UsedPct | VMs | ReadLatAvgMs | WriteLatAvgMs | WriteLatMaxMs |
|---|---|---|---|---|---|---|---|---|---|---|---|
| datastore1 esxi6 | Tier 2 Cluster | VMFS | VMFS 6 on DELL PERC H730 Mini | True | 151 | 149 | 1 | 0 | 0 | 0 | 0 |
| datastore1 esxi7 | Tier 2 Cluster | VMFS | VMFS 6 on DELL PERC H730 Mini | True | 151 | 149 | 1 | 0 | 0 | 0 | 0 |
| datastore1 esxi8 | Tier 2 Cluster | VMFS | VMFS 6 on DELL PERC H730 Mini | True | 151 | 149 | 1 | 0 | 0 | 0 | 0 |
| HQ-Archive1 | Tier 1 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 5120 | 3492 | 32 | 0 | 0.2 | 0 | 0 |
| HQ-ME-DEV-01-SAS | Tier 2 Cluster | VMFS | VMFS 6 on DellEMC ME5 | False | 13984 | 8603 | 38 | 9 | 7.6 | 20.5 | 2039 |
| HQ-ME-DEV-02-SAS | Tier 1 Cluster | VMFS | VMFS 6 on DellEMC ME5 | False | 9313 | 3980 | 57 | 2 | 1.1 | 27.1 | 5610 |
| HQ-ME-FIN-DEV-01-SAS | Tier 2 Cluster | VMFS | VMFS 6 on DellEMC ME5 | False | 4656 | 2107 | 55 | 6 | 0.1 | 1.3 | 1515 |
| HQ-ME-RR-AARCHIVE | Tier 2 Cluster | VMFS | VMFS 6 on DellEMC ME5 | False | 21420 | 2872 | 87 | 1 | 2.5 | 18.4 | 3705 |
| HQ-ME-SIL-01-SAS | Tier 1 Cluster | VMFS | VMFS 6 on DellEMC ME5 | False | 9313 | 4802 | 48 | 7 | 9.4 | 49.2 | 11412 |
| HQ-ME-Vol01-SAS | Tier 1 Cluster | VMFS | VMFS 6 on DellEMC ME5 | False | 9313 | 4748 | 49 | 9 | 9.1 | 27 | 5591 |
| HQ-ME-Vol01-SSD | Tier 2 Cluster | VMFS | VMFS 6 on DellEMC ME5 | False | 4656 | 1354 | 71 | 9 | 0 | 0 | 13 |
| HQ-ME-Vol02-SAS | Tier 1 Cluster | VMFS | VMFS 6 on DellEMC ME5 | False | 9313 | 5362 | 42 | 13 | 10.6 | 38.3 | 4300 |
| HQ-ME-Vol03-SAS | Tier 1 Cluster | VMFS | VMFS 6 on DellEMC ME5 | False | 9313 | 4599 | 51 | 4 | 6.9 | 24.7 | 2329 |
| HQ-SC-DEV-01 | Tier 1 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 6144 | 2452 | 60 | 5 | 0.3 | 0 | 14 |
| HQ-SC-DEV-02 | Tier 1 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 5120 | 2587 | 49 | 2 | 0 | 0 | 2 |
| HQ-SC-DEV-03 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 9216 | 5129 | 44 | 4 | 0.2 | 0.2 | 170 |
| HQ-SC-DEV-04 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 5120 | 3418 | 33 | 1 | 0 | 0 | 54 |
| HQ-SC-DEV-05 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 5120 | 3560 | 30 | 3 | 0.2 | 0 | 10 |
| HQ-SC-DEV-06 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 5120 | 1858 | 64 | 1 | 0 | 0.1 | 41 |
| HQ-SC-K8-MST-01 | Tier 1 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 800 | 243 | 70 | 3 | 0 | 0.1 | 5 |
| HQ-SC-K8-NOD-01 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 10240 | 7797 | 24 | 1 | 0 | 0.2 | 25 |
| HQ-SC-K8-NOD-02 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 10240 | 6508 | 36 | 2 | 0 | 0.4 | 47 |
| HQ-SC-K8-NOD-03 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 10240 | 4356 | 57 | 3 | 0.1 | 1.8 | 32 |
| HQ-SC-K8-NOD-04 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 10240 | 5645 | 45 | 2 | 0.4 | 1.4 | 68 |
| HQ-SC-SW-01 | Tier 1 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 2048 | 1911 | 7 | 24 | 0.3 | 0 | 1 |
| HQ-SC-Vol-01 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 5120 | 3060 | 40 | 6 | 0.1 | 0.1 | 7 |
| HQ-SC-Vol-02 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 8704 | 1728 | 80 | 1 | 0.3 | 0 | 3 |
| HQ-SC-Vol-03 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 5120 | 3634 | 29 | 6 | 0.5 | 0.2 | 106 |
| HQ-SC-Vol-04 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 5120 | 4683 | 9 | 2 | 0.1 | 0 | 2 |
| HQ-SC-Vol-05 | Tier 2 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 5120 | 4286 | 16 | 0 | 0 | 0 | 2 |
| HQ-SC-Vol-06 | Tier 1 Cluster | VMFS | VMFS 6 on COMPELNT Compellent Vol | False | 7168 | 1944 | 73 | 1 | 0.1 | 0.1 | 9 |

## 4. Headroom
| Cluster | Hosts | RamTotalGB | RamUsedGB_ESXi | RamConfiguredRunningGB | RamUsedPct_N1 | RamConfiguredPct_N1 | CpuUsedPct_N1 | vCpuPerCore_N1 | LargestHost | SurvivesOneHostDown | HostsFreeableForHyperV |
|---|---|---|---|---|---|---|---|---|---|---|---|
| Tier 1 Cluster | 4 | 1024 | 748 | 895 | 97 | 117 | 47 | 3.38 | hq-esxi1.cabi.org | False | 0 |
| Tier 2 Cluster | 4 | 1024 | 613 | 754 | 80 | 98 | 48 | 2.25 | hq-esxi4.cabi.org | True | 0 |
| All clusters | 8 | 2048 | 1361 | 1649 | 76 | 92 | 42 | 2.41 | hq-esxi1.cabi.org | True | 0 |

N1 = with that cluster's largest host down (VMs fail over only within their own cluster). The 'All clusters' row treats the estate as one pool: roughly the Hyper-V capacity needed if both tiers land on one Hyper-V cluster. *Configured* RAM matters for Hyper-V because K8s VMs run with Dynamic Memory off and Hyper-V does not overcommit memory the way ESXi does.
HostsFreeableForHyperV = hosts that could leave VMware (largest first) while running VMs' configured RAM fits within 85% of the rest.

Cluster settings:
| Cluster | HAEnabled | HAAdmissionControl | HAFailoverLevel | DrsEnabled | DrsLevel | EVCMode |
|---|---|---|---|---|---|---|
| Tier 1 Cluster | True | True | 1 | True | FullyAutomated |  |
| Tier 2 Cluster | True | True | 1 | True | FullyAutomated |  |

## 5. Kubernetes VMs (pool 'Kubernetes')
| Cluster | VM | Role | Power | Host | Datastore | vCPU | RamGB | DrsOverride | HARestart | MemReservedGB | BalloonedMB | Snapshots | WriteLatAvgMs | WriteLatMaxMs |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| Tier 1 Cluster | kubernetes-master-01 | master | PoweredOn | hq-esxi1.cabi.org | HQ-SC-K8-MST-01 | 2 | 8 | partiallyAutomated | high | 0 | 0 | 0 | 0.4 | 5 |
| Tier 1 Cluster | kubernetes-master-02 | master | PoweredOn | hq-esxi2.cabi.org | HQ-SC-SW-01;HQ-SC-K8-MST-01 | 2 | 8 | partiallyAutomated | high | 0 | 0 | 0 | 0.6 | 4 |
| Tier 1 Cluster | kubernetes-master-03 | master | PoweredOn | hq-esxi2.cabi.org | HQ-SC-SW-01;HQ-SC-K8-MST-01 | 2 | 8 | partiallyAutomated | high | 0 | 0 | 0 | 0.6 | 4 |
| Tier 1 Cluster | Kubernetes-node-02 | worker | PoweredOn | hq-esxi3.cabi.org | HQ-SC-K8-NOD-01 | 8 | 16 | partiallyAutomated | medium | 0 | 0 | 0 | 1.7 | 33 |
| Tier 1 Cluster | Kubernetes-node-04 | worker | PoweredOn | hq-esxi2.cabi.org | HQ-SC-K8-NOD-02 | 8 | 16 | partiallyAutomated | medium | 0 | 0 | 0 | 3.6 | 73 |
| Tier 1 Cluster | kubernetes-node-07 | worker | PoweredOn | hq-esxi2.cabi.org | HQ-SC-K8-NOD-02 | 8 | 16 | partiallyAutomated | medium | 0 | 0 | 0 | 1.7 | 104 |
| Tier 1 Cluster | kubernetes-node-08 | worker | PoweredOn | hq-esxi1.cabi.org | HQ-SC-K8-NOD-03 | 8 | 16 | partiallyAutomated | medium | 0 | 0 | 0 | 1.8 | 33 |
| Tier 1 Cluster | kubernetes-node-09 | worker | PoweredOn | hq-esxi2.cabi.org | HQ-SC-SW-01;HQ-SC-K8-NOD-03 | 8 | 16 | partiallyAutomated | medium | 0 | 0 | 0 | 3.8 | 29 |
| Tier 1 Cluster | kubernetes-node-10 | worker | PoweredOn | hq-esxi3.cabi.org | HQ-SC-K8-NOD-03 | 8 | 16 | partiallyAutomated | medium | 0 | 0 | 0 | 4.4 | 47 |
| Tier 1 Cluster | kubernetes-node-11 | worker | PoweredOn | hq-esxi3.cabi.org | HQ-SC-SW-01;HQ-SC-K8-NOD-04 | 8 | 16 | partiallyAutomated | medium | 0 | 0 | 0 | 3.7 | 69 |
| Tier 1 Cluster | kubernetes-node-12 | worker | PoweredOn | hq-esxi1.cabi.org | HQ-SC-SW-01;HQ-SC-K8-NOD-04 | 8 | 16 | partiallyAutomated | medium | 0 | 0 | 0 | 2 | 22 |

Masters spread over **2** host(s) (NOT fully separated). Etcd target: write latency under 10 ms.

Expected DRS rules:
| Rule | Cluster | Status |
|---|---|---|
| k8s-masters-separate |  | MISSING |
| k8s-workers-a |  | MISSING |
| k8s-workers-b |  | MISSING |

All VM-VM rules (all clusters):
_none found_

## 6. VMware licences
| Name | Edition | Unit | Total | Used | Expires |
|---|---|---|---|---|---|
| vCenter Server 8 Standard | vc.standard.instance | server | 1 | 0 | none shown (perpetual or not recorded) |
| vCenter Server 8 Standard | vc.standard.instance | server | 288 | 1 | 2027-07-18 |
| vSphere 7 Enterprise Plus | esx.enterprisePlus.cpuPackageCoreLimited | cpuPackage:32core | 2 | 0 | none shown (perpetual or not recorded) |
| VMware vSphere 6 Enterprise | esx.enterprise.cpuPackage | cpuPackage | 8 | 0 | none shown (perpetual or not recorded) |
| vSphere 8 Enterprise | esx.enterprise.cpuPackageCoreLimited | cpuPackage:32core | 8 | 8 | none shown (perpetual or not recorded) |
| vSphere 8 Enterprise Plus | esx.enterprisePlus.cpuPackageCoreLimited | cpuPackage:32core | 2 | 0 | none shown (perpetual or not recorded) |
| vSphere 8 Enterprise Plus | esx.enterprisePlus.cpuPackageCoreLimited | cpuPackage:32core | 2 | 2 | none shown (perpetual or not recorded) |
| vSphere 7 Enterprise Plus | esx.enterprisePlus.cpuPackageCoreLimited | cpuPackage:32core | 2 | 0 | none shown (perpetual or not recorded) |
| vSphere 8 Enterprise Plus | esx.enterprisePlus.cpuPackageCoreLimited | cpuPackage:32core | 2 | 2 | none shown (perpetual or not recorded) |
| vSphere 7 Enterprise | esx.enterprise.cpuPackageCoreLimited | cpuPackage:32core | 8 | 0 | none shown (perpetual or not recorded) |
| vSphere 8 Enterprise | esx.enterprise.cpuPackageCoreLimited | cpuPackage:32core | 2 | 2 | none shown (perpetual or not recorded) |
| vSphere 7 Enterprise Plus | esx.enterprisePlus.cpuPackageCoreLimited | cpuPackage:32core | 2 | 0 | none shown (perpetual or not recorded) |
| vSphere 8 Standard (Subscription) | esx.standard.cpuCoreMin | cpuCore:16core | 288 | 0 | 2027-07-18 |
| vSphere 8 Enterprise Plus | esx.enterprisePlus.cpuPackageCoreLimited | cpuPackage:32core | 2 | 2 | none shown (perpetual or not recorded) |
| vSphere 7 Enterprise Plus | esx.enterprisePlus.cpuPackageCoreLimited | cpuPackage:32core | 2 | 0 | none shown (perpetual or not recorded) |

vCenter usually holds the licence, not the support contract. Confirm the support end date on the Broadcom portal.

## 7. Port groups in use (stretch these VLANs to Hyper-V)
| PortGroup | Switch | VLAN | VMs | K8sVMs |
|---|---|---|---|---|
| VLAN5 (Prod Servers) | vSwitch vSwitch1 | 5 | 62 | 0 |
| VLAN4 (Dev Servers) | vSwitch vSwitch2 | 4 | 35 | 11 |
| VLAN100-FINANCE-DEV | vSwitch vSwitch1 | 100 | 5 | 0 |
| VLAN6 (DMZ) | vSwitch vSwitch2 | 6 | 5 | 0 |
| Backup Network | vSwitch vSwitch1 | 3 | 2 | 0 |
| VLAN130 (iSCSI) | vSwitch vSwitch0 | 130 | 2 | 0 |
| VLAN131 (iSCSI) | vSwitch vSwitch1 | 131 | 2 | 0 |
| Sniffer | vSwitch vSwitch3 | 4095 | 1 | 0 |
| VLAN13 (AV) | vSwitch vSwitch0 | 13 | 1 | 0 |
| VLAN15 | vSwitch vSwitch1 | 15 | 1 | 0 |
| VLAN60 (Virtualization) | vSwitch vSwitch1 | 60 | 1 | 0 |
| VLAN8 (BMS) | vSwitch vSwitch0 | 8 | 1 | 0 |

## Problems while collecting
None.

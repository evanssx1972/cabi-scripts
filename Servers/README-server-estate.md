# Server Estate – single source of truth (Grafana /d/cabi-servers)

Same idea as the Laptop Estate: every tool that knows about a server, joined into **one row per server** (hostname, plus serial for physical boxes).

| Source | How | Gives |
|---|---|---|
| AD | LDAPS (`ad.env`, server OS filter) | computer object, OS, last logon |
| PDQ Connect | API (`pdq.env`) | OS build + patch level, reboot required |
| Xensam | export / API (`xensam.env`) | model, serial, **warranty start (hardware age)** |
| Trend Vision One | API (`tv1.env`) | **required agent** |
| Heimdal | API 2.0 (`heimdal.env`) | **required agent**, missing critical/important Microsoft updates |
| windows_exporter | Prometheus | **monitoring**, OS build, pending updates, reboot pending |
| WhatsUp Gold | Prometheus (job `whatsupgold`) | **monitoring** (enrichment only – never creates a server) |
| vCenter | Prometheus (vmware-exporter) | VMs + ESXi hosts, power state, datacenter |
| Hyper-V | WinRM (`hyperv.env`) | hosts (model/serial) + VMs and their state |
| Azure | Resource Graph (`mssecurity.env` app, needs **Reader**) | Azure VMs + Arc servers |
| Linux list | `linux-hosts.txt` | Linux servers |
| Nessus | Prometheus (job `nessus`) | critical/high/known-exploited findings, last scan (enrichment only) |

**Every server must have:** Trend, Heimdal, monitoring (windows_exporter or WUG), a supported OS, critical/important updates within 14 days (Cyber Essentials), and a Nessus scan in the last 30 days.
ESXi hosts are exempt from Trend/Heimdal. Windows 10/11 VMs are left to the laptop/desktop estate.

**Status:** Active (seen in 14 days) · Stale · Dormant (60 days+) · Powered off (hypervisor says off) · Not seen (only in AD / a list).

**OS support dates:** Windows Server 2012 R2 (ended Oct 2023), **2016 ends 12 Jan 2027**, 2019 Jan 2029, 2022 Oct 2031, 2025 Oct 2034; Ubuntu 20.04 ended May 2025, 22.04 Jun 2027, 24.04 2029; RHEL 7 ended Jun 2024, 8 2029, 9 2032. Add others with `SERVER_EOS_EXTRA`.

**Actions (worklist):** P1 install Trend / Heimdal, unsupported OS, updates over 14 days, known-exploited vulns · P2 monitoring missing/down, agent silent, updates due, reboot, OS support ending within 6 months · P3 not scanned by Nessus, powered off / not seen (decommission), hardware over 5 years · P4 duplicates.

## Install (kubernetes-master-01)
1. Copy to `~/scripts`: `server-estate.py`, `laptop-estate.py` (the server collector re-uses its loaders), `server-collector.yaml`, `install-server-collector.sh`.
2. New env files in `~/.config/cabi` (examples in `env-examples`): `heimdal.env`, `hyperv.env`, `linux-hosts.txt`, optional `servers.env`.
3. Prerequisites:
   - **Prometheus URL**: `kubectl -n monitoring get svc | grep prometheus` – put the `…-prometheus` service in `servers.env` as `PROM_URL=http://<svc>.monitoring.svc:9090` if it is not `prom-stack-kube-prome-prometheus`.
   - **Heimdal**: add CABI's public IP to the trusted IPs of the account that owns the API key.
   - **Hyper-V**: FortiGate rule K8s-Nodes → Hyper-V hosts TCP 5985; svc-grafana in *Hyper-V Administrators* + *Remote Management Users*.
   - **Azure**: give the Grafana-Security app registration **Reader** on each subscription.
4. `~/scripts/install-server-collector.sh --discover` – counts and field names per source; then `~/scripts/install-server-collector.sh`.
5. Import `server-estate-dashboard.json` into **3. Infrastructure** (uid `cabi-servers`).

Sources that are not set up yet are simply skipped (shown in *Feed status*), so you can turn them on one at a time.

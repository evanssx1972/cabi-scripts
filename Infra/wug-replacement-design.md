# WhatsUp Gold replacement: design

**Status:** open questions answered, build delivered (alerts off) · 9 Dec 2026 · Steve Evans
**Source:** full WUG API export from 9 Dec 2026: 261 devices, 609 active monitors, 71 groups
**Source of truth:** `infra-devices.csv`: one row per device, 253 devices after clean-up. The build kit is in `C:\scripts\Infra` and on the master in `~/infra`.

---

## 1. The decision

Replace WUG with the **Prometheus + Grafana stack already running on the on-prem cluster**. No Zabbix.

- About 90% of WUG's 609 monitors are things blackbox (ping/HTTP/DNS/TCP) or an existing exporter already does.
- There are only 21 devices with any SNMP monitor, and most of them are covered another way already.
- Nothing new to run. Alerts go through the same Alertmanager, NOC digest and hubs as everything else.

## 2. What WUG does today, and what replaces each part

| WUG monitor | Count | Replacement | New work? |
|---|---|---|---|
| Ping | 254 | blackbox `icmp` probe | Target list only |
| HTTP / HTTPS / SSL cert | 114 | blackbox `http_2xx` / `https` (cert expiry included) | Target list only |
| Windows service monitors (Rapid Recovery, SQL, Veeam, Prophix, LogPoint, AD Sync, DHCP…) | 86 | windows_exporter `service` collector, already on most servers | Add services to include list on 38 servers |
| VMware Tools | 42 | vmware exporter (`vmware_vm_guest_tools_running_status`) | None |
| Meraki Device Status | 23 | Meraki collector | None |
| Interface / SNMP / Fan / PSU / Temp | 51 | Mostly covered already (FortiGate/Meraki collectors, SC collector, windows_exporter). The rest go to snmp_exporter (see §5). | Small |
| DNS | 15 | blackbox `dns` probe against each DC | Target list only |
| SMTP, FTP | 6 | blackbox `tcp_connect` | Target list only |
| K8s URL monitors (9) | 9 | Already in the K8s blackbox job | None, drop from WUG |

## 3. Architecture

```
 wug-replacement-devices.csv  (C:\scripts\wug, edited by hand from now on)
          │
          ▼  build_infra_targets.py
 ┌─────────────────────────────────────────────────────────────┐
 │ ScrapeConfigs (monitoring ns)                               │
 │   infra-icmp · infra-http · infra-https · infra-dns · infra-tcp │
 │   every target labelled: device, site, type, criticality, parent, alerts │
 │ windows-services.txt  → service include list per server     │
 │ snmp-targets.yaml     → snmp_exporter (UPS, NAS, iDRAC, Flowmon) │
 └─────────────────────────────────────────────────────────────┘
          │                         │
   blackbox_exporter          snmp_exporter (new, 1 pod)
          └──────────┬──────────────┘
                 Prometheus ──► recording rules: infra_device_up, infra_site_up
                     │
          ┌──────────┴──────────┐
     Alertmanager           Grafana "Infrastructure" tab (NOC hub)
     (site inhibit rules)   + NOC digest + Director scorecard
```

It's the same pattern as the certificates tab: a CSV generates the targets, so adding a device means adding one row and re-running one command.

### Labels on every probe

| Label | Example | Used for |
|---|---|---|
| `device` | HQ-DC002 | Display name |
| `site` | HQ, Silwood, Kenya, Switzerland, India, Ghana, Pakistan, Uganda, Zambia, iOmart, Azure, Malaysia, Cloud | Dashboard filter, site-down logic |
| `type` | Windows server, Firewall, Switch, Access point, iDRAC, ESXi host… | Dashboard filter |
| `criticality` | critical / standard / info | Alert severity |
| `parent` | site gateway device | Suppresses alerts behind a dead link |
| `alerts` | yes / no | Maintenance and known-noisy devices |

## 4. Alert design

| Alert | Rule | Severity |
|---|---|---|
| **InfraSiteDown** | The site's gateway (`parent`) fails ICMP for 3 min | critical |
| **InfraDeviceDown** | ICMP fails for 5 min (`criticality=critical`: 3 min) | from criticality |
| **InfraCheckFailing** | HTTP/HTTPS/DNS/TCP probe fails for 5 min while the device still answers ping | warning |
| **WindowsServiceDown** | Existing rule. Fires once the services are in the include list. | warning |
| **InfraHardware** | snmp/iDRAC fan, PSU or temperature not OK | warning |
| **InfraProbeLatencyHigh** | Site gateway RTT above 3× its 7-day median for 15 min | info (digest only) |

- **Behind-a-dead-link suppression:** an Alertmanager `inhibit_rules` entry. InfraSiteDown mutes InfraDeviceDown and InfraCheckFailing with the same `site`. This replaces WUG's parent/child dependencies.
- **Maintenance:** set `alerts=no` in the CSV for long-term cases. Use Grafana silences for patch windows.
- **Info devices** (access points, iDRACs) appear on the dashboard and in the morning digest, never in email alerts.

### Site gateways (the `parent` for each site)

| Site | Gateway probed | Note |
|---|---|---|
| HQ | HQ FortiGate Firewall 10.10.5.254 (+ the 2 circuit VIPs, already probed) | |
| Silwood | FortiGate LAN (Silwood) 10.11.5.254 | |
| Switzerland | CH-Meraki-MX65 192.168.20.1 | |
| Kenya | KE-Meraki-MX84 | Not in WUG. Meraki cloud status until its LAN IP is added to the CSV. |
| India | IN-MX84 192.168.24.1 | |
| Ghana | GH-Meraki-MX64W 41.204.51.74 | Public IP. LAN IP better if reachable. |
| Pakistan | PK-Meraki-MX84 192.168.22.1 | |
| Uganda | UG-Meraki-MX84 41.84.198.170 | Public IP |
| Zambia | ZM-Meraki-MX64W 192.168.100.176 | |
| iOmart | NSX Firewall 172.20.0.254 | |
| Malaysia | MY-DC2 192.168.21.15 | Only device there, so it's its own gateway |

## 5. The SNMP that's left

| Device | Today in WUG | Plan |
|---|---|---|
| apcE177B9 (UPS, Switzerland) | APC UPS | snmp_exporter `apcups` module |
| UK-NAS2 (Synology) | Synology status, fan, PSU | snmp_exporter `synology` module |
| FlowMon | 7 Flowmon service monitors | HTTPS + SSH TCP check (in maintenance today, so revisit) |
| CABIKE-SW1 (Cisco) | Temperature, fan, PSU | snmp_exporter `if_mib` + Cisco env |
| SCv3020 × 2 | Fan, temperature, PSU | Already in the SC collector; drop from WUG |
| HQ-DC002 (physical) | Fan, temperature, PSU | Its iDRAC via snmp_exporter `dell_idrac` |
| 19 iDRACs | Ping, some HTTP | ICMP plus `dell_idrac` global status (one SNMP read per iDRAC) |
| Interface monitors on DCs, IO-BIGW1, IOM_A2, CH APs | Interface up | windows_exporter `net` / Meraki collector; drop SNMP |

## 6. Dashboard: "Infrastructure" tab in the NOC hub

1. **Sites strip:** one tile per site, green/amber/red from `infra_site_up` and the share of devices up. Clicking a tile filters the tab to that site.
2. **Right now:** Up · Down · Checks failing · Alerts off. Same tiles as today's WUG dashboard.
3. **Problems first:** table of devices down and failing checks, with site, type, since-when and the check name.
4. **Honeycomb:** every device, grouped by type, coloured by worst check. Uses the Polystat panel you already have.
5. **All devices:** filterable table: device, site, type, ICMP RTT, 30-day availability, checks, exporter coverage.
6. **Device drill-down:** RTT and packet loss history, check history, and a link to the Windows/VMware/Network dashboard for that device.

Variables: `site`, `type`, `criticality`. The Director scorecard tile "Network & servers (WhatsUp Gold)" switches over to `infra_device_up`.

## 7. Network prerequisite (do first)

WUG probes from hq-wug1. The new probes come from the K8s nodes (10.10.4.0/24). The FortiGate and the Meraki site-to-site VPNs must allow **ICMP, TCP 80/443/53/25/21 and UDP 161 (SNMP) from 10.10.4.0/24** to every site subnet. Otherwise the overseas sites will all show as down on day one. Check which policies hq-wug1 uses today and clone them for the K8s subnet.

Also: the 2008 / 2008 R2 servers can't run current windows_exporter. They get ICMP and port checks only. All of these are on the EOL list anyway.

## 8. Clean-up before migrating

| Item | Devices |
|---|---|
| Duplicates (drop) | 10.10.4.147 ×2, CABIUK-EFEED ×2, DevDB01 ×2, HQ-BMS1 ×2, HQ-FAZ1 ×3, UG-Meraki-MX84 ×2 |
| No address | Cisco Meraki – CABI, IN-AP5, KE-AP-Upstairs (use Meraki collector status instead) |
| In maintenance (alerts off, review) | Biolomics2, CABIPK-FS1, CABIUK-KOFAX1, FlowMon, iDRAC-JJRK9X2, UK-QMS, uk-spSingle |
| Down now | CABIWEB1 + CABIWEB2 (iOmart): POMS monitor |
| EOL OS (2008/2012) | 17 servers, listed in the CSV `notes` column |

## 9. Delivery plan

| Step | What | When |
|---|---|---|
| 0 | Firewall/VPN rules for 10.10.4.0/24 (§7) | Before step 2 |
| 1 | Review the CSV: sites, gateways, criticality, drops | Done 9 Dec |
| 2 | Generator + blackbox ScrapeConfigs + recording rules + alerts (alerts off at first) | Today |
| 3 | Infrastructure tab in the NOC hub | Today |
| 4 | Windows service include lists on the 38 servers (`Deploy-WindowsExporter.ps1 -Services`) | This week |
| 5 | snmp_exporter for UPS / NAS / iDRAC / Kenya switch | This week |
| 6 | **Parallel run:** a comparison panel shows every device where WUG and Grafana disagree. Alerts on. | 2–3 weeks |
| 7 | Cut over: WUG alerting off, Director tile switched, `wug-collector` CronJob and WUG dashboard retired, WUG licence not renewed | By end of February 2027. **WUG licence renews 29 March 2027.** |

## 10. Decisions (9 Dec 2026)

1. **Kenya gateway** is KE-Meraki-MX84. It's not in WUG, so it was added to the CSV. Until its LAN IP is added it's checked by Meraki cloud status only.
2. **CN-CAAS-Z1** (China) is no longer used, so it's dropped. **MY-DC2** (Malaysia) stays.
3. **HTTP monitors** only check the host, so `http` / `https` probe `/`.
4. **WUG licence renews 29 March 2027.** That's the hard deadline for step 7.
5. **Removed** (9 Dec, after the first run): Biolomics2, CABIUK-KOFAX1, FlowMon, UK-QMS, uk-spSingle, CABIPK-FS1, iDRAC-JJRK9X2 and development-kubernetes. Also removed: the storage-network rows (192.168.130/131.x, isolated iSCSI) and FortiGate VLAN14. The HQ APs are now checked by FortiGate status instead of ping, because WUG's IPs for them were stale.
6. **Zambia** is offline most days because of mains power cuts. Its MX and switch are `alerts=no` and checked by Meraki status only. A gateway with `alerts=no` stops InfraSiteDown for its whole site; the site still shows on the dashboard.
7. **Lost pings over the VPN:** a check only counts as down when every attempt in the last 2 minutes failed (4 tries).

## 11. Build kit (`C:\scripts\Infra` → `~/infra`)

| File | What it is |
|---|---|
| `infra-devices.csv` | The device list: name, address, site, type, checks, gateway, parent, criticality, alerts, notes |
| `build_infra_targets.py` | Turns the CSV into `infra-targets.yaml` (ScrapeConfigs), `infra-rules.yaml` (device list and recording rules) and `windows-services.csv` (for step 4) |
| `infra-blackbox.yaml` | A blackbox exporter of its own (modules icmp, http_any, tcp_connect, dns_cabi). Non-root, with ping allowed via `net.ipv4.ping_group_range`. |
| `infra-alerts.yaml` | InfraSiteDown, InfraDeviceDown (critical/warning/info by criticality), InfraCheckFailing, InfraManyDevicesDown, InfraCollectorDown. Devices behind a down gateway are muted. |
| `build_infra_dashboard.py` | Source dashboard `cabi-infra`, shown as the Infrastructure tab of the NOC hub |
| `install-infra.sh` | `./install-infra.sh` (all, alerts off) · `--test` (ping the gateways) · `--targets` (after editing the CSV) · `--alerts` (switch alerts on) |

Recording rules: `infra:device_info`, `infra:check_up`, `infra:device_up`, `infra:device_state` (0 OK / 1 check failing / 2 down), `infra:device_rtt_seconds`, `infra:site_up`, `infra:site_devices`, `infra:site_devices_down`, `infra:no_data`. The rules and alerts were unit-tested with promtool, including that devices behind a down Kenya gateway are muted.

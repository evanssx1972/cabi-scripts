# Infrastructure Software EOL Catalogue (Xensam → endoflife.date → Grafana)

```
Xensam export (CSV)  ─┐
manual-inventory.csv ─┼─► Build-EolCatalogue.ps1 ─► eol-catalogue.json ─► Grafana (Infinity data source)
product-map.csv      ─┘          │                                       ▲
                                 └── endoflife.date API (live EOL dates) ─┘ live lookup panels
```

| File | What it is |
|---|---|
| `Build-EolCatalogue.ps1` | Reads the Xensam export, maps products to endoflife.date, pulls EOL dates, writes the catalogue |
| `product-map.csv` | Regex → endoflife.date product rules (~55 common infra products). Extend it from `eol-unmapped.csv` |
| `Get-LifecycleInventory.ps1` | Collects OS + lifecycle-relevant components from AD/WinRM, Linux (SSH) and Kubernetes (kubectl) |
| `manual-inventory.csv` | Appliances with no agent: FortiGate, FortiAnalyzer, ESXi, vCenter. **Edit cycles/counts to match your estate** |
| `custom-lifecycle.csv` | EOL dates for products endoflife.date doesn't cover: FortiAnalyzer, FortiClient EMS, FortiClient. **FortiClient dates need filling in** from the Fortinet lifecycle portal |
| `grafana-eol-dashboard.json` | Dashboard to import into Grafana |

## 1a. Recommended: OS + components inventory (no full software list needed)

`Get-LifecycleInventory.ps1` collects only what has its own lifecycle:

- **OS** (edition + feature version/build) for every active domain computer, read from AD. Servers are also checked live over WinRM.
- **.NET Framework** release, **.NET / ASP.NET Core / Desktop runtimes**, **PowerShell 7**, **SQL Server instances**.
- Installed programs matching a short list of lifecycle-relevant products (Java, Python, Tomcat, Exchange, Veeam…).

- **Exchange Server** (2016 / 2019 / Subscription Edition) and **FortiClient / FortiClient EMS** on Windows.
- **Linux** (Ubuntu, RHEL, Rocky, Debian) over SSH with key auth: `-LinuxHosts` or `-LinuxHostFile` (one host per line), `-SshUser`.
- **Kubernetes / AKS** control-plane and node-pool versions from kubectl: `-KubeContexts all` (run `az aks get-credentials` for each cluster first).

In-box components (IIS, PowerShell 5.1, Hyper-V, .NET Framework 4.7+) are supported for as long as the OS is, so the OS row covers them.

```powershell
.\Get-LifecycleInventory.ps1 -FromAD -IncludeClients -LinuxHostFile .\linux-hosts.txt -SshUser svc_inventory -KubeContexts all -OutFile .\lifecycle-inventory.csv
.\Build-EolCatalogue.ps1 -XensamExport .\lifecycle-inventory.csv -ManualFile .\manual-inventory.csv -OutputPath D:\inetpub\wwwroot\eol
```

Windows 10/11 releases are matched by build and edition. For example, Windows 11 22H2 Pro reached EOL in Oct 2024 and Enterprise in Oct 2025. The catalogue shows the device names on each release cycle.

## 1b. Alternative: export from Xensam

In Xensam, open your software inventory view (software products / installations), filter to servers if you only want infrastructure,
and export the view to **CSV** (or XLSX if you have the `ImportExcel` module). You need at least a product name column; version,
publisher and installation/device count columns are used if present.

The script auto-detects common column names (`Software`/`Product`/`Name`, `Version`, `Publisher`/`Manufacturer`,
`Installations`/`Devices`/`Count`). If your export uses different headers, pass them explicitly:

```powershell
.\Build-EolCatalogue.ps1 -XensamExport .\export.csv -ProductColumn 'Product' -CountColumn 'Installations'
```

If there's no count column, each row is counted as one install (works for per-device exports).

> To automate fully, Xensam has a REST API — ask Xensam support for the API docs/key and replace the CSV import step with an API call.

## 2. Build the catalogue

```powershell
.\Build-EolCatalogue.ps1 -XensamExport .\xensam-software.csv -OutputPath D:\inetpub\wwwroot\eol
# behind a proxy:  -Proxy http://proxy.cabi.org:8080
```

Outputs: `eol-catalogue.json` (for Grafana), `eol-catalogue.csv` (for Excel), `eol-unmapped.csv` (products to consider mapping).

**How a release cycle is matched** (shown in the *Matched by* column):
`name` – release name appears in the product name (Windows Server **2019**) ·
`label-year` – year matches the release label (SQL Server **2016** → 2016 SP3, assumes latest SP) ·
`version` – version prefix (8.0.11 → .NET **8.0**) ·
`fixed`/`manual` – you set the cycle. If a row shows *cycle not matched*, put the cycle name (as shown on endoflife.date) in the `Cycle` column of the map.

Schedule it daily with Task Scheduler so EOL status/days stay current; re-export from Xensam as often as you like (weekly is plenty).

## 3. Grafana

1. Install the **Infinity** data source plugin (`yesoreyeram-infinity-datasource`).
2. In the Infinity data source settings → *Security* → *Allowed hosts*, add `https://endoflife.date` and the host serving `eol-catalogue.json`.
3. Host `eol-catalogue.json` somewhere Grafana can reach over HTTP(S): an IIS/nginx folder, or an Azure Storage static website/blob (`azcopy copy eol-catalogue.json "https://<acct>.blob.core.windows.net/$web/eol/"`).
4. Dashboards → New → Import → upload `grafana-eol-dashboard.json`, then set the **Catalogue JSON URL** variable at the top and save.

**Extended support:** Ubuntu Pro ESM, RHEL ELS, AKS long-term support and Windows ESU appear in the *Extended support ends* column. A release past standard support that still has paid cover is shown as **EOL – extended support only** (dark orange), not plain EOL. Treat that as "covered only if we've bought it".

**Fortinet:** FortiOS dates come from endoflife.date. FortiAnalyzer and EMS dates are in `custom-lifecycle.csv`; I took them from endoflife.ai, which says it copies Fortinet's lifecycle portal. Check them against support.fortinet.com → Product Life Cycle and add the FortiClient (agent) dates there. FortiClient on endpoints is best taken from an EMS endpoint export and added to the inventory CSV, using the same columns.

**Dashboard sections**

- Headline stats: already EOL, EOL ≤ 6 / ≤ 12 months, supported, installs on EOL software, unknown
- Catalogue table: product, release, owner, installs, versions seen, end of active support, EOL date, days to EOL (colour-coded), status, latest patch, link
- EOL-by-year bar chart (planning view for refresh/budget cycles)
- Unmapped Xensam products (to grow `product-map.csv`)
- Live lookup: pick products in the *Live lookup products* dropdown to see every release cycle straight from endoflife.date

Category and Owner come from `product-map.csv` (Systems / Security / DevOps) — change them to named owners if you want.

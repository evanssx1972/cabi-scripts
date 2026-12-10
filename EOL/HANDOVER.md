# EOL Catalogue: handover to the Grafana project

This was built in the Security project on 17 Nov 2026. The code is in `C:\scripts\EOL` (Steve's PC) and has been copied to **UK-PS1**, the server that runs it.

## What it is
A software end-of-life catalogue for CABI infrastructure, shown in Grafana.

`Get-LifecycleInventory.ps1` collects data → `Build-EolCatalogue.ps1` enriches it with EOL dates (endoflife.date API, plus `custom-lifecycle.csv` for Fortinet) → `eol-catalogue.json` → Grafana (Infinity data source). `Run-EolCatalogue.ps1` runs the whole sequence as a scheduled task.

**What's collected, and how:**
- **Every active domain computer:** OS from AD (Windows 10/11 split by feature version and Pro vs Enterprise, Windows Server).
- **Servers, over WinRM:**
  - .NET Framework, the .NET runtimes and PowerShell 7
  - SQL Server and Exchange (2016, 2019 or Subscription Edition)
  - FortiClient and FortiClient EMS
  - Java, Python and similar
- **Linux:** Ubuntu and RHEL over SSH (`linux-hosts.txt`, key auth as `svc_inventory`).
- **AKS / Kubernetes:** versions via kubectl contexts.
- **Entered by hand** (`manual-inventory.csv`): FortiGate (FortiOS), FortiAnalyzer, ESXi, vCenter.
- **Extended support** (Ubuntu Pro ESM, RHEL ELS, AKS LTS, ESU) is shown as "EOL – extended support only".

## Grafana side (Grafana runs in Kubernetes)
- **Plugin, data source and dashboard loading:** `k8s/grafana-values-infinity.yaml` installs the Infinity plugin (`yesoreyeram-infinity-datasource`), adds the data source (uid `infinity`) with allowed hosts `https://endoflife.date` and `http://eol-catalogue.monitoring.svc.cluster.local`, and turns on the dashboard sidecar (label `grafana_dashboard: "1"`, annotation `grafana_folder`). **Not yet merged into the real Helm values. Adjust it to match the actual chart, namespace and existing data sources.**
- **Catalogue web server:** `k8s/eol-catalogue-web.yaml` is an nginx-unprivileged Deployment and Service in `monitoring`. It serves ConfigMap `eol-catalogue-data` (optional mount, no subPath). **Not yet applied.**
- **Publishing:** `Run-EolCatalogue.ps1` (PublishMode `Kubernetes`) server-side-applies ConfigMaps `eol-catalogue-data` and `grafana-dashboard-eol-catalogue` (folder "Infrastructure") using `$GrafanaCtx` / `$GrafanaNs`.
- **Dashboard:** `grafana-eol-dashboard.json`. Its variables are `ds` (Infinity), `catalogue_url` (defaults to the in-cluster service URL above) and `product` (live endoflife.date lookups).
  - Panels: headline stats, the catalogue table (status colours, days to EOL, extended support, devices), EOL by year, unmapped products, and repeating live-lookup tables.

## Current status / open issues (as of the last run on UK-PS1)
1. **Collector bug fixed but not re-tested:** a helper named `R` clashed with PowerShell's `r` alias (Invoke-History), so 92 of 104 servers returned no data. It's now renamed `Add-Result`. Re-run and check `lifecycle-inventory.scan-status.csv`; expect most servers to show Reached.
2. **12 servers unreachable over WinRM:** reasons are in the status CSV. Likely WinRM or firewall, admin rights, or stale AD objects.
3. **`$GrafanaCtx = 'aks-prod'` is a placeholder:** the context doesn't exist for the account on UK-PS1. Run `kubectl config get-contexts` (or `az aks get-credentials`, then `kubelogin convert-kubeconfig -l azurecli`) and set the real name. The script now checks this up front.
4. **FortiClient (agent) lifecycle dates are blank** in `custom-lifecycle.csv`. Fill them in from support.fortinet.com → Product Life Cycle. The FortiAnalyzer and EMS dates came from endoflife.ai and should be checked there too.
5. **`manual-inventory.csv` versions and counts are placeholders** (FortiOS 7.4, FAZ 7.4, ESXi 8.0 ×4, vCenter 8.0).
6. **Still to do:**
   - schedule it (Task Scheduler on UK-PS1, run as a service account rather than `sp_sevans`)
   - give that account kubectl rights to create and update ConfigMaps in the Grafana namespace
   - make sure the Grafana pod can reach grafana.com and endoflife.date

## Notable EOL findings (from the 17 Nov 2026 data)
- **.NET:** .NET 8 and 9 reached EOL on 10 Nov 2026; the target is .NET 10 LTS (supported to Nov 2028). .NET Framework 4.6.2 reaches EOL on 12 Jan 2027.
- **Windows:** Windows Server 2016 reaches EOL on 12 Jan 2027. Windows 11 23H2 Enterprise and 24H2 Pro have already reached EOL.
- **SQL Server and Exchange:** SQL Server 2016 reached EOL in Jul 2026. Exchange 2016 and 2019 reached EOL in Oct 2025.
- **Fortinet:** FortiOS 7.2 reached EOL on 30 Sep 2026, and FortiAnalyzer 7.2 on 11 Oct 2026.
- **AKS:** 1.33 is EOL, and 1.34 reaches EOL on 30 Nov 2026.
- **Linux:** Ubuntu 20.04 is past standard support, and 22.04's standard support ends in Jun 2027.

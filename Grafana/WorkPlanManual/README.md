# IT Operations work plan - Grafana dashboard (manual refresh)

Dashboard: **https://internal-grafana.cabi.org/d/cabi-workplan**

## How it works

```
 Your PC: save the workbook, then run  .\Publish-WorkPlan.ps1
     | reads the workbook (last saved version), checks it, works out every panel's figures,
     | writes small CSV files and pushes them with kubectl
     v
 On-prem cluster, namespace monitoring
     ConfigMap workplan-data  ->  workplan-files (tiny read-only web server, Grafana-only)
     v
 Grafana (Infinity plugin reads the CSVs)  ->  dashboard updates within about a minute
```

No database, no app registration, no scheduled job, nothing on HQ-AUTO1. The dashboard changes only when someone runs
`Publish-WorkPlan.ps1`; the "Data as of" tile shows when the workbook was saved and when it was published.

## Each time you want the dashboard updated

```powershell
cd C:\Scripts\Grafana\WorkPlanManual
.\Publish-WorkPlan.ps1
```

It finds the workbook in your synced Team Planning folder (or use `-WorkbookPath`) and publishes with the publish-only
key in `%USERPROFILE%\\.kube\\workplan-publisher.yaml`. It works with the workbook
open in Excel, but reads the last **saved** version - save first.

If the workbook doesn't look right (a column moved, a tab renamed, most tasks with no status or health) it stops with
"Not published" and the dashboard keeps the previous figures.

## Setup (once)

Your PC only has kubectl access to AKS, so the one-off install runs on **kubernetes-master-01**. It also creates a
**publish-only key** for your PC: a kubectl config that can update the work plan data (ConfigMap
`monitoring/workplan-data`) and nothing else.

1. **Infinity plugin in Grafana** (kubernetes-master-01). Grafana is its own Helm release (`grafana`, chart 9.0.0):
   ```bash
   helm get values grafana -n monitoring > ~/grafana-values-backup-$(date +%F).yaml
   helm upgrade grafana grafana/grafana -n monitoring --version 9.0.0 --reuse-values --set 'plugins[0]=yesoreyeram-infinity-datasource'
   ```
2. **Install** (kubernetes-master-01): copy `setup-on-master.sh`, `workplan-files.yaml` and `workplan-dashboard.json` there, then
   `./setup-on-master.sh`. Installs the CSV web server, then adds the "Work plan (CSV)" data source and the dashboard
   through the Grafana API (this Grafana has no sidecars), and writes `~/workplan-publisher.yaml` (the key).
   It asks for a **Grafana service account token with the Admin role**: Grafana > Administration > Users and access >
   Service accounts > Add (`workplan-setup`, role Admin) > Add token (expiry 1 day). Delete the service account afterwards.
3. **Copy the key to your PC** (VPN on), then delete it from the server:
   ```powershell
   scp <you>@kubernetes-master-01:~/workplan-publisher.yaml $HOME\.kube\workplan-publisher.yaml
   ```
   `Publish-WorkPlan.ps1` finds it there automatically.
4. **First publish** (PC): `.\Publish-WorkPlan.ps1`

Key housekeeping: `./setup-on-master.sh --revoke-key` invalidates it (lost laptop, someone leaving);
`./setup-on-master.sh --key` makes a new one. The key does not expire on its own.
(`Install-WorkPlanDashboard.ps1` does the same install from a PC that has full kubectl access to the on-prem cluster.)

## Dashboard

| Row | Panels |
|---|---|
| Overview | Active, In progress, Needs attention, Due in 3 weeks, Done, Data as of |
| Needs attention | Needs attention (worst first), Due in the next three weeks |
| Shape of the work | Task health, Progress against goals, Tasks by owner and status, Active tasks by due quarter |
| Trend and capacity | Opened vs closed, Open at month end, Capacity this quarter, Utilisation, Capacity by quarter |
| Compliance | Last 2 weeks and next 4 months (days to go counted on the publish date) |
| All tasks (collapsed) | Full task list - use the funnel icon on a column to filter by owner, workstream, goal... |

Definitions as the original dashboard: Active = Not started, In progress, Blocked. Needs attention = health Overdue,
Blocked, Late start or Planner date missed. The figures are worked out in `Publish-WorkPlan.ps1`, so to change a
definition, change it there and publish again.

To change the layout: edit in Grafana, **Share > Export > Save to file**, replace `workplan-dashboard.json`, commit,
re-run `.\Install-WorkPlanDashboard.ps1`. (Provisioned dashboards can't be saved in the Grafana UI.)

## Troubleshooting

| Symptom | Fix |
|---|---|
| "Plugin not found" on panels | Setup step 1 |
| Panels say "No data" right after install | Run `.\Publish-WorkPlan.ps1` - nothing is shown until the first publish |
| Old figures after publishing | Wait a minute (Kubernetes refreshes the files), then reload the dashboard |
| "Not published - the work plan failed its checks" | The Work plan tab layout changed - columns are read by position (A=ID ... L=Status, R=Health, S=Team goal) |
| `kubectl apply failed` / timeout | VPN off, or port 6443 to the master blocked (`Test-NetConnection <master> -Port 6443`); key revoked - make a new one |
| `Forbidden` | The key only allows ConfigMap workplan-data - re-run `./setup-on-master.sh` if it was removed |
| Number columns shown as text | The Infinity query's column type - edit the panel query, set the column to Number |

Check without publishing: `.\Publish-WorkPlan.ps1 -NoPush -OutFolder C:\Temp\workplan` (writes the CSVs only).
Remove everything: `.\Install-WorkPlanDashboard.ps1 -Remove`.

## Files

| File | What |
|---|---|
| `Publish-WorkPlan.ps1` | Reads the workbook (no Excel or modules needed), checks it, writes the panel CSVs, pushes them |
| `setup-on-master.sh` | One-off setup on kubernetes-master-01 + the publish-only key |
| `Install-WorkPlanDashboard.ps1` | Same setup from a PC with full on-prem kubectl access (not needed otherwise) |
| `workplan-files.yaml` | Service, Deployment (nginx-unprivileged, read-only) and NetworkPolicy |
| `workplan-dashboard.json` | Grafana dashboard, uid `cabi-workplan` |

The automatic version (database + nightly loader) is in `Grafana\WorkPlan` if you ever want to switch.

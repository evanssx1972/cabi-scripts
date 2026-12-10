# IT Operations work plan - Grafana dashboard

Grafana version of the work plan dashboard, refreshed automatically after the 7pm Planner pull.
Dashboard: **https://internal-grafana.cabi.org/d/cabi-workplan**

## How it works

```
 Azure Automation (7pm runbook, Sync-WorkPlanToPlanner -Weekly)
        | writes planner-latest.csv
        v
 SharePoint: Systems Engineering > Documents > Team Planning
        IT_Operations_Work_Plan_2026-2027.xlsx  +  planner-latest.csv
        |
        |  CronJob monitoring/workplan-loader, every 15 min 06:00-23:45
        |  - asks SharePoint if either file changed (eTag); if not, stops
        |  - downloads, parses, sanity-checks, loads in ONE transaction
        v
 PostgreSQL  monitoring/workplan-db  (database "workplan")
        |  grafana_reader (read-only)
        v
 Grafana  internal-grafana.cabi.org/d/cabi-workplan
```

**When does the dashboard update?** Within about 15 minutes of the 7pm pull, and of anyone saving the workbook.

**What the 7pm pull refreshes:** `planner-latest.csv` drives the **Planner** row (late tasks, tasks without a W number).
The work plan figures come from the values **Excel last saved** in the workbook (the Health column is a formula), so they
change when someone refreshes and saves the workbook. The "Data as of" tile shows both times.

**Why not a step in the 7pm runbook?** The runbook runs in Azure and cannot reach the database inside the on-prem cluster.
Watching for the files to change gives the same "right after the pull" result without changing the runbook.

**Safety:** a workbook with a moved column or missing tab fails the sanity checks *before* the database is touched;
the dashboard keeps showing the last good load, the job is marked failed and `WorkPlanRefreshFailed` alerts.

## Dashboard

Same definitions as the original work plan dashboard (Active = Not started, In progress, Blocked; Needs attention = health
Overdue, Blocked, Late start or Planner date missed). Filters: Owner, Workstream, Team goal, Capacity quarter.

| Row | Panels |
|---|---|
| Overview | Active, In progress, Needs attention, Due in 3 weeks, Done, Data as of, Last refresh |
| Needs attention | Needs attention table (worst first), Due in the next three weeks |
| Shape of the work | Task health, Progress against goals, **Needs attention day by day** (new - builds from daily snapshots), Tasks by owner and status, Active tasks by due quarter |
| Trend and capacity | Opened vs closed, Open at month end, Planned vs available days, Utilisation |
| Compliance | Last 2 weeks and next 4 months, days to go coloured |
| Planner (live) | Late in Planner, Planner tasks without a W number, late task list |

## Setup (once)

### 1. App registration (Entra admin centre)

1. **App registrations > New registration**: `CABI Grafana work plan loader`, single tenant, no redirect URI.
2. **API permissions > Add > Microsoft Graph > Application permissions > `Sites.Selected`** > **Grant admin consent**.
   Sites.Selected = no access to any site until one is granted explicitly (step 2).
3. **Certificates & secrets > New client secret**, 24 months. Copy the value.
   **Add the expiry date to the Compliance tab of the work plan** so it gets renewed in time.
4. Note the **Application (client) ID** and **Directory (tenant) ID**.

### 2. Grant read on the Systems Engineering site only (your PC, as a Global or SharePoint admin)

```powershell
cd C:\Scripts\Grafana\WorkPlan
.\Grant-WorkPlanSiteAccess.ps1 -ClientId <application id> -WhatIf
.\Grant-WorkPlanSiteAccess.ps1 -ClientId <application id>
```

### 3. Credentials file (kubernetes-master-01)

Copy `workplan.env.example` to `~/.config/cabi/workplan.env`, fill in the three IDs/secret, **no quotes**, then
`chmod 600 ~/.config/cabi/workplan.env`.

### 4. Install

Copy this folder to kubernetes-master-01 (e.g. `~/scripts/workplan/`) and run:

```bash
./install-workplan.sh
```

It creates the database (passwords generated and kept in Secret `workplan-db`), the loader CronJob, the alert rules, the
Grafana data source and the dashboard (via the kube-prometheus-stack sidecars), then does a test load and prints its log.

## Day to day

| Task | Command (kubernetes-master-01) |
|---|---|
| Load now (e.g. just saved the workbook) | `./install-workplan.sh --load` |
| After editing the loader, schema or dashboard | `./install-workplan.sh --update` |
| Recent runs | `kubectl -n monitoring get jobs -l app.kubernetes.io/name=workplan-loader` |
| Log of a run | `kubectl -n monitoring logs job/<name>` |
| Load history | `kubectl -n monitoring exec -it workplan-db-0 -- psql -U postgres workplan -c "select loaded_at,status,tasks,note from workplan.refresh_log order by id desc limit 10"` |
| Pause | `kubectl -n monitoring patch cronjob workplan-loader -p '{"spec":{"suspend":true}}'` |

To change the dashboard: edit it in Grafana, **Share > Export > Save to file**, replace `workplan-dashboard.json` in the
repo, commit, then `./install-workplan.sh --update`. (Provisioned dashboards can't be saved in the Grafana UI.)

## Alerts (PrometheusRule cabi-workplan-alerts, via the existing Alertmanager email routing)

| Alert | Means |
|---|---|
| WorkPlanRefreshFailed | Loads failing for 45 min - workbook layout changed, permission removed, secret expired |
| WorkPlanLoaderNotRunning | No loader run for 9 hours - CronJob suspended or failing to start |
| WorkPlanPlannerPullMissing | planner-latest.csv not updated for 27 hours - the 7pm runbook failed or didn't run. If the runbook doesn't run at weekends, raise the threshold. |

## Troubleshooting

| Symptom | Fix |
|---|---|
| `HTTP 401` / `AADSTS7000215` | Client secret wrong or expired - new secret, update workplan.env, `--update` |
| `HTTP 403` from SharePoint | Site not granted - run step 2 |
| `failed sanity checks` | Work plan tab layout changed (columns are read by position, as in workplan-dashboard-export.py) - fix `parse_workbook()` in the loader |
| Panels: "data source not found" | Grafana picks up new data sources within a minute; otherwise check the `grafana-sc-datasources` sidecar log |
| Panels empty but loads OK | Check the Owner/Workstream/Goal filters are on All |

## Files

| File | What |
|---|---|
| `workplan-loader.py` | Reads SharePoint, parses the workbook + Planner pull, loads PostgreSQL, pushes `workplan_*` metrics |
| `workplan-schema.sql` | Tables and views (applied by the loader on every load, idempotent) |
| `workplan-db-init.sh` | First-start DB setup: `workplan_loader` (owner) and `grafana_reader` (read-only) |
| `workplan-k8s.yaml` | Service, StatefulSet, NetworkPolicy, CronJob, PrometheusRule |
| `workplan-dashboard.json` | Grafana dashboard, uid `cabi-workplan` |
| `install-workplan.sh` | Installs / updates everything |
| `Grant-WorkPlanSiteAccess.ps1` | One-off Sites.Selected grant |
| `workplan.env.example` | Template for `~/.config/cabi/workplan.env` |

Manual / test loads: `python3 workplan-loader.py --dry-run`, `--file workbook.xlsx [--planner planner-latest.csv]`,
`--csv-dir <folder with tasks/trend/capacity/compliance.csv>`.

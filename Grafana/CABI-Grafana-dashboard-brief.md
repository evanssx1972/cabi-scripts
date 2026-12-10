# CABI Grafana – brief for building a new dashboard

Give this whole file to Claude at the start of the conversation ("Read this first, then help me build a dashboard for …").
It describes how CABI's Grafana is set up and the house rules, so the dashboard drops straight in.
Owner of the platform: Steve Evans (Systems Engineering Manager). Ask Steve before changing anything shared.

## 1. The platform

| | |
|---|---|
| Grafana | https://internal-grafana.cabi.org – Grafana **12.0** (OSS), Helm release `grafana` in namespace `monitoring` on the **on-prem Kubernetes cluster** (kubernetes-master-01), not AKS |
| Sign-in | Microsoft (Entra ID). Developers = Viewer. The Platform team edits |
| Metrics | kube-prometheus-stack, Helm release `prom-stack` (namespace `monitoring`). Prometheus data source uid **`PBFA97CFB590B2093`** |
| Pushgateway | `http://pushgateway.monitoring.svc:9091` (in-cluster, no persistence) – where most collectors push |
| Infinity plugin | Installed (`yesoreyeram-infinity-datasource`). Data sources: `cabi-workplan-csv` (work plan CSVs), `cabi-eol-infinity` (EOL catalogue). Each Infinity data source has an **allowed hosts** list – a new URL needs adding there |
| Dashboard loading | **No sidecar / no provisioning for our dashboards.** Dashboards are imported (Dashboards → New → Import, or the Grafana API `POST /api/dashboards/db`) |
| Alerting | Prometheus rules (`PrometheusRule` objects, label `release: prom-stack`) → Alertmanager → email. Not Grafana-managed alerts |

## 2. How data gets into Grafana – pick one pattern

1. **Already in Prometheus?** Check first in Grafana → Explore (Prometheus). Kubernetes, nodes, Windows servers (`job="windows"`), VMware, websites (blackbox), WhatsUp Gold (`job="whatsupgold"`), UptimeRobot, Veeam (`job="veeam"`), Freshservice (`job="freshservice"`), security tools (`mssecurity`, `tv1`, `ems`, FortiAnalyzer) are all there. Many dashboards need no new collector at all.
2. **An API or system with no exporter → collector script + Pushgateway.** A small bash script (curl + jq) that calls the API read-only, writes Prometheus text format and `PUT`s it to `$PUSHGATEWAY_URL/metrics/job/<name>`. It runs as a Kubernetes **CronJob** in `monitoring` (image alpine:3.20, installs bash/curl/jq at start, ServiceAccount `cabi-collector`). Credentials go in Secret `cabi-collector-creds` as a `<name>.env` file; scripts in ConfigMap `cabi-collector-scripts`. Steve's `install-collectors.sh` creates/updates both – send him the script, the CronJob YAML and the list of env variables needed; **never put keys in the script or the dashboard**.
   - Always push a `<name>_up` (1/0) and `<name>_collector_last_run_timestamp` metric, so a "collector down" alert is possible.
   - Use a **read-only** service account / API key for the source system.
3. **A spreadsheet or a small table (no time series) → CSV/JSON served in-cluster + Infinity.** The file is published into a ConfigMap and served by a tiny nginx (see `workplan-files`, `eol-catalogue`); the dashboard reads it with the Infinity data source. Good for lists, owners, dates.

## 3. Dashboard house rules

- **uid** `cabi-<short-name>` (lowercase), title in plain English. Keep the uid stable – links use it (`/d/<uid>`).
- **Data source by uid** in every panel and target (Prometheus `PBFA97CFB590B2093`, or the Infinity uid), or a `datasource` variable. No `${DS_...}` import inputs.
- **Folder** (pick on the Import screen; folder decides who can see it):
  `0. Management` · `1. Start here` · `2. Apps & releases` (open to everyone) · `3. Kubernetes & AKS` · `4. Servers, network & backups` · `5. Security` · `6. Helpdesk` · `7. Monitoring admin`. Not "General".
- Top row: a short **text panel** saying what the dashboard is for and where the data comes from, then **stat tiles** (green/amber/red thresholds explained in each tile's description), then detail tables/graphs.
- Every panel has a **description** (the ⓘ) in plain English: what it shows, the threshold, what to do.
- Clickable tiles: field **data links** with `"oneClick": true`, pointing at the detail dashboard or the same dashboard with `var-...` set. Keep variables in links with `${var:queryparam}` and `${__url_time_range}`.
- Dark theme default, UK date format, no emojis.
- Export the finished JSON (Share → Export → Save to file, "Export for sharing externally" **off**) and give it to Steve – he keeps the master copy in `C:\scripts` and the Grafana project.

## 4. Gotchas we've already hit

- **Infinity `filterExpression`** works on the column *names as shown* (the `text`, not the `selector`), and only on columns the query returns. Either give filtered columns `text` = selector and rename them afterwards with an *Organize fields* transformation, or include them and hide them. Symptom when wrong: red ⚠ on the panel and the filter ignored (all rows counted).
- **Bar gauge / stat with `displayName: ${__data.fields.Person}`**: don't also set `reduceOptions.fields` to a regex of the value column – the display name changes and nothing matches ("No data"). Leave `fields` empty.
- **Pushgateway has no persistence** – after a Pushgateway restart metrics are missing until the next collector run; make tiles say "No data" sensibly (`noValue`).
- Helm values for prom-stack are **three files** – only Steve changes them.
- Dashboards imported first into General keep their own permissions after a move – import straight into the right folder.

## 5. Alerts (optional)

`PrometheusRule` in `monitoring` with label `release: prom-stack`. Labels: `severity: warning|critical|info`, and `team: security` / `team: helpdesk` for routing (default goes to the infrastructure email list). Always add a "collector down" rule (`time() - <name>_collector_last_run_timestamp > 1800`). Use `for:` so short blips don't email.

## 6. What to hand to Steve

1. The dashboard JSON (uid `cabi-…`) and which folder it goes in.
2. If a collector is needed: the script, the CronJob YAML (schedule offset from other jobs, e.g. `7-59/15`), the env variable names for `cabi-collector-creds` (not the values), and the source system's read-only account details to set up.
3. Any `PrometheusRule` YAML.
4. Firewall needs: collectors run from the on-prem nodes (10.10.4.0/24).

## 7. Safety

- No passwords, API keys or tokens in dashboards, scripts or chat – keys live only in `cabi-collector-creds`.
- Read-only access to source systems.
- Ops data stays in the restricted folders; only `1. Start here` and `2. Apps & releases` are open to everyone (including anonymous viewers).

# SQL Server monitoring POC (replacing Datadog for the DBA team)

Grafana/Prometheus version of what the DBAs get from Datadog today: SQL Server health, workload, waits, databases,
backups, Agent jobs, Always On, live running queries and blocking, plus email alerts. Nothing is installed on the SQL
Servers: one `sql_exporter` pod on the on-prem cluster logs in to each instance with a read-only login. The Windows side
(CPU, disks, services, patching) already comes from windows_exporter.

```
SQL Server  <--TCP 1433, read-only login--  sql-exporter pod (monitoring ns)  -->  Prometheus  -->  Grafana "SQL Server" + alerts (DBA email list)
            <--TCP 1433, same login--------  Grafana data source "SQL - <name>"  (Live section only, on demand)
```

## Files (copy the folder to `~/scripts/sql` on kubernetes-master-01)

| File | What it does |
|---|---|
| `01-create-monitoring-login.sql` | DBAs run it on each POC instance: login `cabi_monitor` (VIEW SERVER STATE, VIEW ANY DEFINITION, read on msdb backup/job tables) |
| `sql-servers.txt.example` | Server list template -> `sql-servers.txt` |
| `collectors/*.collector.yml` | The DMV queries: instance, database, backup, agent, hadr |
| `sql-exporter.yaml` | ServiceAccount + Role (read one Secret), Deployment, Service, ServiceMonitor |
| `install-sql-exporter.sh` | Builds the Secret (connection strings) and config from the list, applies, restarts, tests each server |
| `mssql-alerts.yaml` | PrometheusRule `cabi-mssql-alerts` (recording rules + 17 alerts, label `team: dba`) |
| `patch-email-mssql.py` | Adds the DBA email route/receiver to `~/prom-stack-email.yaml` |
| `add-grafana-sql-datasources.sh` | One Grafana MSSQL data source per server for the Live section |
| `build_sql_dashboard.py` -> `sqlserver-dashboard.json` | Dashboard uid `cabi-sqlserver` |
| `publish-sql-dashboard.sh` | Imports it to Archive and gives the DBA Grafana team View on it |

## Install (on kubernetes-master-01 as its)

```bash
# 0. DBAs: run 01-create-monitoring-login.sql on each POC instance (set the password first).
#    Network: TCP 1433 (and UDP 1434 for named instances) from 10.10.4.0/24 to the SQL Servers.

# 1. copy the kit from the PC (C:\scripts\SQL) to the master
scp -r C:\scripts\SQL its@kubernetes-master-01:~/scripts/sql       # from the PC (PowerShell)

# 2. server list and login (on the master)
cd ~/scripts/sql && chmod +x *.sh
cp sql-servers.txt.example sql-servers.txt && nano sql-servers.txt
install -m 600 /dev/null ~/.config/cabi/sql-monitor.env && nano ~/.config/cabi/sql-monitor.env
#   SQLMON_USER=cabi_monitor
#   SQLMON_PASSWORD='the password from step 0'

# 3. exporter (prints a table: each server UP/DOWN, version, databases, jobs)
./install-sql-exporter.sh

# 4. alerts + email route to the DBAs
kubectl create -f mssql-alerts.yaml          # later changes: kubectl replace -f mssql-alerts.yaml
python3 patch-email-mssql.py --to "dba1@cabi.org, dba2@cabi.org, s.evans@cabi.org"
cd ~ && helm upgrade prom-stack prometheus-community/kube-prometheus-stack -n monitoring \
  --version $(helm list -n monitoring -f '^prom-stack$' -o json | jq -r '.[0].chart' | sed 's/.*-//') \
  -f prom-stack-values.yaml -f prom-stack-email.yaml -f prom-stack-scrapeconfig.yaml

# 5. Grafana: live data sources, dashboard, DBA access
cd ~/scripts/sql
./add-grafana-sql-datasources.sh             # prints the plugin id; if it is not "mssql" rebuild with --mssql-type <id>
python3 build_sql_dashboard.py
./publish-sql-dashboard.sh "DBA"             # Grafana team name of the DBAs
```

Check: Explore -> `up{job="mssql"}` (1 per server), then https://internal-grafana.cabi.org/d/cabi-sqlserver.
Adding a server later: add a line to `sql-servers.txt`, run the login script on it, re-run `./install-sql-exporter.sh`
and `./add-grafana-sql-datasources.sh`.

Windows side: the SQL Servers must be in `windows-targets.yaml`. `Deploy-WindowsExporter.ps1` with no names only picks
Server 2019/2025 from AD, so name the SQL Servers explicitly: `.\Deploy-WindowsExporter.ps1 -ComputerName SQL01,SQL02`.

## Load on the SQL Servers

Per instance: 2 connections at most. Every minute: performance counters, wait stats, sessions/requests (a few ms).
Every minute: database list, file sizes, file I/O, volumes. Every 5 minutes: msdb backup history and Agent jobs.
The Live section's queries run only while someone has that section open (it is collapsed by default).
The sessions show in sp_who2 / Activity Monitor as program `cabi-sql-exporter` (exporter) and `Grafana` (live views).

## Troubleshooting

| Symptom | Fix |
|---|---|
| Server DOWN in the install test | `kubectl -n monitoring logs deploy/sql-exporter \| grep -i error`. Login failed = login script / password / Windows-auth-only server (use an AD account, see the bottom of the SQL script). i/o timeout = firewall. |
| Some panels empty for one server | A collector query failed on that version/permission: the log line names the collector. Express edition has no Agent (Agent panels empty, expected). |
| Live section says "data source not found" | Run `add-grafana-sql-datasources.sh`; pick the server in "Live: SQL Server". |
| Backup ages wrong on AG secondaries | msdb only records backups taken on that replica - look at the replica where backups run. |

## Remove after the POC (if not adopted)

```bash
kubectl delete -f ~/scripts/sql/sql-exporter.yaml; kubectl -n monitoring delete secret mssql-exporter-dsn; kubectl -n monitoring delete cm sql-exporter-config
kubectl -n monitoring delete prometheusrule cabi-mssql-alerts
# Grafana: delete data sources "SQL - *" and dashboard cabi-sqlserver; DBAs: DROP USER/LOGIN cabi_monitor
```

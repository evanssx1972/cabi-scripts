"""SQL Server dashboard (uid cabi-sqlserver) for the DBA POC - replaces the Datadog SQL Server views.
Prometheus (sql_exporter, job="mssql") for history and alerts, plus a collapsed "Live" section that queries the selected
SQL Server directly through its Grafana data source ("SQL - <name>", made by add-grafana-sql-datasources.sh).
  python3 build_sql_dashboard.py                      -> sqlserver-dashboard.json next to this script
  python3 build_sql_dashboard.py --mssql-type grafana-mssql-datasource   (if the add-datasources script said so)
"""
import argparse, json, os
ap = argparse.ArgumentParser(); ap.add_argument('--mssql-type', default='mssql'); args = ap.parse_args()
DS = {"type": "prometheus", "uid": "${datasource}"}
SQLDS = {"type": args.mssql_type, "uid": "${sqlds}"}
F = 'job="mssql",env=~"$env",server=~"$server"'
R = 'env=~"$env",server=~"$server"'            # recording rules (job label dropped)
panels, pid = [], iter(range(1, 400))

def t(expr, legend="", ref="A", table=False, instant=True):
    d = {"datasource": DS, "expr": expr, "legendFormat": legend, "refId": ref, "instant": instant, "range": not instant}
    if table: d["format"] = "table"
    return d
def row(title, y, collapsed=False, inner=None):
    panels.append({"id": next(pid), "type": "row", "title": title, "collapsed": collapsed, "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": inner or []})
def stat(title, expr, x, y, steps, unit="none", desc="", w=3, decimals=0, novalue="0", link=None):
    p = {"id": next(pid), "type": "stat", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": 4},
        "targets": [t(expr)], "fieldConfig": {"defaults": {"unit": unit, "decimals": decimals, "noValue": novalue, "color": {"mode": "thresholds"},
        "thresholds": {"mode": "absolute", "steps": [{"color": c, "value": v} for v, c in steps]}}, "overrides": []},
        "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}, "colorMode": "background", "graphMode": "none",
                    "justifyMode": "center", "textMode": "value", "orientation": "auto", "wideLayout": True, "showPercentChange": False}}
    if link: p["links"] = [{"title": "Details", "url": link}]
    panels.append(p)
def ts(title, targets, x, y, w, unit, desc="", h=8, mx=None, stack=False, mn=0, into=None):
    d = {"unit": unit, "custom": {"drawStyle": "line", "lineWidth": 2, "fillOpacity": 30 if stack else 8, "showPoints": "never", "spanNulls": True,
                                  "stacking": {"mode": "normal" if stack else "none", "group": "A"}}}
    if mn is not None: d["min"] = mn
    if mx is not None: d["max"] = mx
    (into if into is not None else panels).append({"id": next(pid), "type": "timeseries", "title": title, "description": desc, "datasource": DS,
        "gridPos": {"x": x, "y": y, "w": w, "h": h}, "targets": targets, "fieldConfig": {"defaults": d, "overrides": []},
        "options": {"legend": {"showLegend": True, "displayMode": "table", "placement": "right", "calcs": ["lastNotNull", "max"]}, "tooltip": {"mode": "multi", "sort": "desc"}}})
def ov(name, *props): return {"matcher": {"id": "byName", "options": name}, "properties": list(props)}
def P(i, v): return {"id": i, "value": v}
TH = lambda *s: P("thresholds", {"mode": "absolute", "steps": [{"color": c, "value": v} for v, c in s]})
BG = P("custom.cellOptions", {"type": "color-background", "mode": "basic"})
TXT = P("custom.cellOptions", {"type": "color-text", "mode": "basic"})
GAUGE = P("custom.cellOptions", {"type": "gauge", "mode": "basic", "valueDisplayMode": "text"})
UPMAP = P("mappings", [{"type": "value", "options": {"1": {"text": "Up", "color": "green", "index": 0}, "0": {"text": "DOWN", "color": "red", "index": 1}}}])
NEVER = P("mappings", [{"type": "range", "options": {"from": 1e11, "to": 1e14, "result": {"text": "NONE (60 d)", "color": "red", "index": 0}}}])
def table(title, targets, x, y, w, h, desc, organize, overrides, sort=None, defaults_unit=None, into=None, ds=DS, extra_tx=None):
    dflt = {"custom": {"align": "auto", "cellOptions": {"type": "auto"}, "filterable": True, "inspect": True}, "noValue": "-", "decimals": 0}
    if defaults_unit: dflt["unit"] = defaults_unit
    tx = ([{"id": "merge", "options": {}}] if len(targets) > 1 else []) + (extra_tx or []) + ([{"id": "organize", "options": organize}] if organize else [])
    (into if into is not None else panels).append({"id": next(pid), "type": "table", "title": title, "description": desc, "datasource": ds,
        "gridPos": {"x": x, "y": y, "w": w, "h": h}, "targets": targets, "transformations": tx,
        "fieldConfig": {"defaults": dflt, "overrides": overrides},
        "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": False, "reducer": ["sum"], "fields": ""},
                    "sortBy": [{"displayName": sort[0], "desc": sort[1]}] if sort else []}})
def org(rename, order, exclude=()):
    return {"excludeByName": {"Time": True, **{e: True for e in exclude}}, "renameByName": rename, "indexByName": {k: i for i, k in enumerate(order)}}

y = 0
# ================= Right now
row("Right now", y); y += 1
stat("SQL instances up", f'count(up{{{F}}} == 1) or vector(0)', 0, y, [(None, "green")], desc="Instances the collector logged in to on its last poll (every minute).")
stat("Not reachable", f'count(up{{{F}}} == 0) or vector(0)', 3, y, [(None, "green"), (1, "red")],
     desc="Collector cannot log in: SQL service stopped, server down, login/password wrong, or TCP 1433 blocked from the Kubernetes nodes.")
stat("Databases not online", f'count(mssql_database_online{{{F}}} == 0) or vector(0)', 6, y, [(None, "green"), (1, "red")],
     desc="Any state other than ONLINE (RESTORING, RECOVERING, SUSPECT, OFFLINE...). See the Databases table.")
stat("Blocked requests", f'sum(mssql_requests{{{F},state="blocked"}}) or vector(0)', 9, y, [(None, "green"), (1, "orange"), (10, "red")],
     desc="Requests waiting on another session right now. Who is blocking: open Live > Blocking.")
stat("Backups overdue", f'count(cabi:mssql_last_full_or_diff:seconds{{{R},database!="model"}} > 26*3600) or vector(0)', 12, y, [(None, "green"), (1, "orange")],
     desc="Databases with no full or differential backup in 26 hours (or none in the last 60 days). From msdb backup history.")
stat("Log backups overdue", f'count(cabi:mssql_backup_age:seconds{{{R},type="log",recovery_model=~"FULL|BULK_LOGGED",database!="model"}} > 4*3600) or vector(0)', 15, y,
     [(None, "green"), (1, "orange")], desc="FULL / BULK_LOGGED recovery databases with no log backup in 4 hours.")
stat("Agent jobs failing", f'count(mssql_agent_job_last_outcome{{{F},enabled="yes"}} == 0) or vector(0)', 18, y, [(None, "green"), (1, "orange")],
     desc="Enabled SQL Agent jobs whose last run failed.")
stat("Deadlocks (24 h)", f'sum(round(increase(mssql_perf_total{{{F},counter="deadlocks"}}[24h]))) or vector(0)', 21, y, [(None, "green"), (1, "orange"), (20, "red")])
y += 4

# ================= Instances
q = [t(f'max by (server, host, env) (up{{{F}}})', ref="A", table=True),
     t(f'max by (server, version, product_level, edition) (mssql_info{{{F}}})', ref="B", table=True),
     t(f'max by (server) (mssql_uptime_seconds{{{F}}})', ref="C", table=True),
     t(f'max by (server) (mssql_cpu_percent{{{F},source="sql"}})', ref="D", table=True),
     t(f'max by (server) (mssql_cpu_percent{{{F},source="other"}})', ref="E", table=True),
     t(f'max by (server) (mssql_perf{{{F},counter="user_connections"}})', ref="F", table=True),
     t(f'sum by (server) (rate(mssql_perf_total{{{F},counter="batch_requests"}}[5m]))', ref="G", table=True),
     t(f'max by (server) (mssql_perf{{{F},counter="page_life_expectancy"}})', ref="H", table=True),
     t(f'max by (server) (mssql_perf{{{F},counter="total_server_memory_bytes"}})', ref="I", table=True),
     t(f'max by (server) (mssql_host_memory_bytes{{{F}}})', ref="J", table=True),
     t(f'sum by (server) (mssql_requests{{{F},state="blocked"}})', ref="K", table=True),
     t(f'sum by (server) (mssql_requests{{{F},state="active"}})', ref="L", table=True),
     t(f'count by (server) (mssql_database_online{{{F}}})', ref="M", table=True),
     t(f'max by (server) (mssql_agent_running{{{F}}})', ref="N", table=True),
     t(f'max by (server) (mssql_cpu_count{{{F}}})', ref="O", table=True)]
table("SQL Server instances", q, 0, y, 24, 8,
      "One row per instance. SQL CPU = this instance; Other CPU = everything else on the server. Page life expectancy = seconds a page stays in memory "
      "(falling sharply = memory pressure). Click a server name to filter the dashboard; the host name opens the Windows dashboard.",
      org({"server": "Server", "host": "Windows host", "env": "Env", "version": "Version", "product_level": "Update", "edition": "Edition",
           "Value #A": "State", "Value #C": "Up for", "Value #D": "SQL CPU", "Value #E": "Other CPU", "Value #F": "Connections",
           "Value #G": "Batch req/s", "Value #H": "Page life exp.", "Value #I": "SQL memory", "Value #J": "Server RAM",
           "Value #K": "Blocked", "Value #L": "Active requests", "Value #M": "Databases", "Value #N": "Agent", "Value #O": "CPUs"},
          ["server", "env", "Value #A", "version", "product_level", "Value #D", "Value #E", "Value #G", "Value #F", "Value #L", "Value #K",
           "Value #H", "Value #I", "Value #J", "Value #O", "Value #M", "Value #N", "Value #C", "host", "edition"], ["Value #B"]),
      [ov("Server", P("links", [{"title": "Only this server", "url": "/d/cabi-sqlserver?var-server=${__value.raw}&${__url_time_range}"}])),
       ov("Windows host", P("links", [{"title": "Windows dashboard", "url": "/d/cabi-windows?var-server=${__value.raw}&${__url_time_range}"}])),
       ov("State", UPMAP, BG, P("custom.width", 80)),
       ov("SQL CPU", P("unit", "percent"), P("min", 0), P("max", 100), GAUGE, TH((None, "green"), (80, "orange"), (90, "red"))),
       ov("Other CPU", P("unit", "percent"), TXT, TH((None, "text"), (30, "orange"))),
       ov("Batch req/s", P("decimals", 1)),
       ov("Page life exp.", P("unit", "s"), TXT, TH((None, "red"), (300, "orange"), (1000, "text"))),
       ov("SQL memory", P("unit", "bytes")), ov("Server RAM", P("unit", "bytes")), ov("Up for", P("unit", "s")),
       ov("Blocked", BG, TH((None, "transparent"), (1, "orange"), (10, "red"))),
       ov("Agent", P("mappings", [{"type": "value", "options": {"1": {"text": "Running", "color": "green", "index": 0}, "0": {"text": "STOPPED", "color": "red", "index": 1}}}]), TXT, P("noValue", "n/a"))],
      sort=("Server", False))
y += 8

# ================= Workload
row("Workload", y); y += 1
ts("Batch requests / s", [t(f'sum by (server) (rate(mssql_perf_total{{{F},counter="batch_requests"}}[5m]))', "{{server}}", instant=False)], 0, y, 12, "reqps",
   desc="T-SQL batches received per second - the best single measure of how busy an instance is.")
ts("SQL Server CPU", [t(f'mssql_cpu_percent{{{F},source="sql"}}', "{{server}}", instant=False)], 12, y, 12, "percent", mx=100,
   desc="CPU used by sqlservr.exe (SQL Server's scheduler monitor, once a minute)."); y += 8
ts("User connections", [t(f'mssql_perf{{{F},counter="user_connections"}}', "{{server}}", instant=False)], 0, y, 8, "none")
ts("Active and blocked requests", [t(f'sum by (server) (mssql_requests{{{F},state="active"}})', "{{server}} active", instant=False),
                                   t(f'sum by (server) (mssql_requests{{{F},state="blocked"}})', "{{server}} blocked", ref="B", instant=False)], 8, y, 8, "none")
ts("Compilations / s (vs batches)", [t(f'sum by (server) (rate(mssql_perf_total{{{F},counter="compilations"}}[5m]))', "{{server}} compilations", instant=False),
                                     t(f'sum by (server) (rate(mssql_perf_total{{{F},counter="recompilations"}}[5m]))', "{{server}} recompilations", ref="B", instant=False)],
   16, y, 8, "ops", desc="Compilations above ~10-20% of batch requests = plans not being reused (ad hoc SQL, missing parameterisation)."); y += 8
ts("Transactions / s by database (top 10)", [t(f'topk(10, sum by (server, database) (rate(mssql_database_transactions_total{{{F},database!~"tempdb|master|model|msdb"}}[5m])))',
   "{{server}} {{database}}", instant=False)], 0, y, 12, "ops")
ts("Lock waits, timeouts and deadlocks / min", [t(f'sum by (server, counter) (rate(mssql_perf_total{{{F},counter=~"lock_waits|lock_timeouts|deadlocks"}}[5m])) * 60',
   "{{server}} {{counter}}", instant=False)], 12, y, 12, "none"); y += 8

# ================= Waits
row("Waits - what SQL Server is waiting on", y); y += 1
ts("Wait time by category (seconds waited per second)", [t(f'sum by (category) (rate(mssql_wait_seconds_total{{{F}}}[5m]))', "{{category}}", instant=False)],
   0, y, 16, "s", stack=True, h=9,
   desc="Pick one server for a clear picture. CPU = runnable queries waiting for a scheduler; Lock = blocking; Buffer IO = reading data pages from disk; "
        "Log IO = writing the transaction log (disk latency on the log volume); Network IO = the client is slow to read results; Memory = waiting for memory grants; "
        "Parallelism = CXPACKET exchanges. Idle/background waits are excluded.")
table("Wait share (selected period)", [t(f'sum by (category) (increase(mssql_wait_seconds_total{{{F}}}[$__range]))', ref="A", table=True)], 16, y, 8, 9,
      "Where the waiting went over the time range shown.", org({"category": "Category", "Value": "Waited"}, ["category", "Value"]),
      [ov("Waited", P("unit", "s"), GAUGE, P("color", {"mode": "continuous-BlYlRd"}))], sort=("Waited", True))
y += 9

# ================= Memory
row("Memory", y); y += 1
ts("Page life expectancy", [t(f'mssql_perf{{{F},counter="page_life_expectancy"}}', "{{server}}", instant=False)], 0, y, 8, "s",
   desc="Seconds a data page stays in the buffer pool. Look for sudden drops rather than a fixed number; sustained low values with high Buffer IO waits = not enough memory.")
ts("SQL memory in use vs target", [t(f'mssql_perf{{{F},counter="total_server_memory_bytes"}}', "{{server}} in use", instant=False),
                                   t(f'mssql_perf{{{F},counter="target_server_memory_bytes"}}', "{{server}} target", ref="B", instant=False)], 8, y, 8, "bytes",
   desc="Target = what SQL Server wants (max server memory). In use well below target after a restart is normal (warming up).")
ts("Memory grants pending", [t(f'mssql_perf{{{F},counter="memory_grants_pending"}}', "{{server}}", instant=False)], 16, y, 8, "none",
   desc="Queries waiting for memory to start. Should be 0."); y += 8

# ================= Databases
row("Databases", y); y += 1
q = [t(f'max by (server, database, state, recovery_model, log_reuse_wait) (mssql_database_online{{{F}}})', ref="A", table=True),
     t(f'sum by (server, database) (mssql_database_size_bytes{{{F},type="data"}})', ref="B", table=True),
     t(f'sum by (server, database) (mssql_database_size_bytes{{{F},type="log"}})', ref="C", table=True),
     t(f'max by (server, database) (mssql_log_used_percent{{{F}}})', ref="D", table=True),
     t(f'max by (server, database) (cabi:mssql_backup_age:seconds{{{R},type="full"}})', ref="E", table=True),
     t(f'max by (server, database) (cabi:mssql_backup_age:seconds{{{R},type="diff"}})', ref="F", table=True),
     t(f'max by (server, database) (cabi:mssql_backup_age:seconds{{{R},type="log"}})', ref="G", table=True),
     t(f'1000 * max by (server, database) (cabi:mssql_io_read_latency:seconds{{{R},file_type="data"}})', ref="H", table=True),
     t(f'1000 * max by (server, database) (cabi:mssql_io_write_latency:seconds{{{R},file_type="log"}})', ref="I", table=True),
     t(f'sum by (server, database) (rate(mssql_database_transactions_total{{{F}}}[5m]))', ref="J", table=True)]
table("Databases", q, 0, y, 24, 11,
      "One row per database. Log reuse wait = why the log cannot be truncated (LOG_BACKUP: log backups not running; ACTIVE_TRANSACTION: a long open transaction). "
      "Backup ages come from msdb (Veeam application-aware backups included); NONE (60 d) = no backup recorded on this server in the last 60 days. "
      "Read latency = data files, write latency = log file (over 20 ms is slow).",
      org({"server": "Server", "database": "Database", "state": "State", "recovery_model": "Recovery", "log_reuse_wait": "Log reuse wait",
           "Value #B": "Data size", "Value #C": "Log size", "Value #D": "Log used", "Value #E": "Last full", "Value #F": "Last diff",
           "Value #G": "Last log backup", "Value #H": "Read ms", "Value #I": "Log write ms", "Value #J": "Tx/s"},
          ["server", "database", "state", "recovery_model", "Value #B", "Value #C", "Value #D", "log_reuse_wait", "Value #E", "Value #F", "Value #G",
           "Value #J", "Value #H", "Value #I"], ["Value #A"]),
      [ov("State", P("mappings", [{"type": "value", "options": {"ONLINE": {"text": "ONLINE", "color": "green", "index": 0}}},
                                  {"type": "regex", "options": {"pattern": "^(?!ONLINE).*", "result": {"color": "red", "index": 1}}}]), TXT),
       ov("Data size", P("unit", "bytes"), P("decimals", 1)), ov("Log size", P("unit", "bytes"), P("decimals", 1)),
       ov("Log used", P("unit", "percent"), P("min", 0), P("max", 100), GAUGE, TH((None, "green"), (75, "orange"), (90, "red"))),
       ov("Log reuse wait", P("mappings", [{"type": "value", "options": {"NOTHING": {"text": "-", "index": 0}}}]), TXT,
          P("color", {"mode": "fixed", "fixedColor": "text"})),
       ov("Last full", P("unit", "s"), NEVER, TXT, TH((None, "text"), (8*86400, "orange"), (15*86400, "red"))),
       ov("Last diff", P("unit", "s"), NEVER, TXT, TH((None, "text"), (26*3600, "orange"))),
       ov("Last log backup", P("unit", "s"), NEVER, TXT, TH((None, "text"), (4*3600, "orange"), (24*3600, "red"))),
       ov("Read ms", P("decimals", 1), TXT, TH((None, "text"), (20, "orange"), (50, "red"))),
       ov("Log write ms", P("decimals", 1), TXT, TH((None, "text"), (10, "orange"), (20, "red"))),
       ov("Tx/s", P("decimals", 1))],
      sort=("Server", False))
y += 11
ts("Data + log size (growth)", [t(f'sum by (server) (mssql_database_size_bytes{{{F}}})', "{{server}}", instant=False)], 0, y, 8, "bytes",
   desc="Total allocated size of all database files per instance - for capacity planning.")
ts("Log used % (top 10)", [t(f'topk(10, mssql_log_used_percent{{{F}}})', "{{server}} {{database}}", instant=False)], 8, y, 8, "percent", mx=100)
table("Volumes holding database files", [t(f'100 * max by (server, volume) (mssql_volume_free_bytes{{{F}}}) / max by (server, volume) (mssql_volume_size_bytes{{{F}}})', ref="A", table=True),
                                         t(f'max by (server, volume) (mssql_volume_free_bytes{{{F}}})', ref="B", table=True),
                                         t(f'max by (server, volume) (mssql_volume_size_bytes{{{F}}})', ref="C", table=True)], 16, y, 8, 8,
      "Includes mount points.", org({"server": "Server", "volume": "Volume", "Value #A": "Free %", "Value #B": "Free", "Value #C": "Size"},
                                    ["server", "volume", "Value #A", "Value #B", "Value #C"]),
      [ov("Free %", P("unit", "percent"), P("decimals", 1), BG, TH((None, "red"), (5, "orange"), (10, "green"))),
       ov("Free", P("unit", "bytes"), P("decimals", 1)), ov("Size", P("unit", "bytes"), P("decimals", 1))], sort=("Free %", False))
y += 8

# ================= Disk I/O
row("Disk I/O (file latency)", y); y += 1
ts("Read latency - data files (ms)", [t(f'1000 * max by (server) (cabi:mssql_io_read_latency:seconds{{{R},file_type="data"}})', "{{server}} worst db", instant=False)], 0, y, 8, "ms",
   desc="Worst database per server, 10-minute average. Under 10 ms good, over 20 ms slow (SAN / datastore).")
ts("Write latency - log files (ms)", [t(f'1000 * max by (server) (cabi:mssql_io_write_latency:seconds{{{R},file_type="log"}})', "{{server}} worst db", instant=False)], 8, y, 8, "ms",
   desc="Every commit waits for the log write. Over 5-10 ms slows down every transaction (WRITELOG waits).")
ts("Throughput", [t(f'sum by (server) (rate(mssql_io_read_bytes_total{{{F}}}[5m]))', "{{server}} read", instant=False),
                  t(f'sum by (server) (rate(mssql_io_written_bytes_total{{{F}}}[5m]))', "{{server}} write", ref="B", instant=False)], 16, y, 8, "Bps"); y += 8

# ================= Backups and SQL Agent
row("SQL Agent jobs", y); y += 1
q = [t(f'max by (server, job_name, category) (mssql_agent_job_last_outcome{{{F},enabled=~"$jobs"}})', ref="A", table=True),
     t(f'max by (server, job_name) (mssql_agent_job_last_run_age_seconds{{{F},enabled=~"$jobs"}})', ref="B", table=True),
     t(f'max by (server, job_name) (mssql_agent_job_failures_24h{{{F},enabled=~"$jobs"}})', ref="C", table=True)]
table("SQL Agent jobs", q, 0, y, 24, 9, "Last run of each job (from msdb, every 5 minutes). Failure messages: Live > Job failures.",
      org({"server": "Server", "job_name": "Job", "category": "Category", "Value #A": "Last outcome", "Value #B": "Last ran", "Value #C": "Failures (24 h)"},
          ["server", "job_name", "Value #A", "Value #B", "Value #C", "category"]),
      [ov("Last outcome", P("mappings", [{"type": "value", "options": {
            "0": {"text": "FAILED", "color": "red", "index": 0}, "1": {"text": "Succeeded", "color": "green", "index": 1},
            "2": {"text": "Retry", "color": "orange", "index": 2}, "3": {"text": "Cancelled", "color": "orange", "index": 3},
            "4": {"text": "Running", "color": "blue", "index": 4}, "5": {"text": "Never run", "color": "text", "index": 5}}}]), BG),
       ov("Last ran", P("unit", "s"), P("mappings", [{"type": "value", "options": {"-1": {"text": "never", "index": 0}}}])),
       ov("Failures (24 h)", TXT, TH((None, "text"), (1, "red")))],
      sort=("Last outcome", False))
y += 9

# ================= Availability groups
row("Always On availability groups", y, collapsed=True, inner=[]); agrow = panels[-1]; yy = y + 1
table("Replicas", [t(f'max by (server, ag, replica, role) (mssql_ag_replica_healthy{{{F}}})', ref="A", table=True),
                   t(f'max by (server, ag, replica) (mssql_ag_replica_connected{{{F}}})', ref="B", table=True)], 0, yy, 10, 8,
      "As seen from each monitored instance (the primary sees every replica). Empty = no availability groups.",
      org({"server": "Seen from", "ag": "AG", "replica": "Replica", "role": "Role", "Value #A": "Health", "Value #B": "Connected"},
          ["ag", "replica", "role", "Value #A", "Value #B", "server"]),
      [ov("Health", P("mappings", [{"type": "value", "options": {"1": {"text": "HEALTHY", "color": "green", "index": 0}, "0": {"text": "NOT HEALTHY", "color": "red", "index": 1}}}]), BG),
       ov("Connected", P("mappings", [{"type": "value", "options": {"1": {"text": "Yes", "color": "green", "index": 0}, "0": {"text": "NO", "color": "red", "index": 1}}}]), TXT)],
      into=agrow["panels"])
ts("Log send queue (data at risk)", [t(f'max by (ag, replica, database) (mssql_ag_log_send_queue_bytes{{{F}}})', "{{replica}} {{database}}", instant=False)], 10, yy, 7, "bytes",
   into=agrow["panels"])
ts("Redo queue (failover time)", [t(f'max by (ag, replica, database) (mssql_ag_redo_queue_bytes{{{F}}})', "{{replica}} {{database}}", instant=False)], 17, yy, 7, "bytes",
   into=agrow["panels"])
y += 1

# ================= Windows host
row("Windows host (from windows_exporter)", y, collapsed=True, inner=[]); hrow = panels[-1]; yy = y + 1
W = 'instance=~"$host"'
ts("Server CPU (all processes)", [t(f'cabi:windows_cpu_used:percent{{{W}}}', "{{instance}}", instant=False)], 0, yy, 8, "percent", mx=100, into=hrow["panels"])
ts("Server memory used", [t(f'cabi:windows_memory_used:percent{{{W}}}', "{{instance}}", instant=False)], 8, yy, 8, "percent", mx=100, into=hrow["panels"],
   desc="SQL Server normally takes memory up to max server memory and keeps it - 90%+ can be normal on a SQL Server.")
ts("Disk free", [t(f'cabi:windows_disk_free:percent{{{W}}}', "{{instance}} {{volume}}", instant=False)], 16, yy, 8, "percent", mx=100, into=hrow["panels"])
hrow["panels"].append({"id": next(pid), "type": "text", "title": "", "gridPos": {"x": 0, "y": yy + 8, "w": 24, "h": 2},
    "options": {"mode": "markdown", "content": "Full detail (services, patching, reboot pending, disks): **[Windows Server Health](/d/cabi-windows?var-server=${host})**. "
    "Servers missing here are not in windows-targets.yaml yet - run `Deploy-WindowsExporter.ps1 -ComputerName <server>`."}})
y += 1

# ================= Live (direct SQL queries, collapsed so they only run when opened)
live, yy = [], y + 1
LIVE_DESC = "Live query on the selected SQL Server (picker 'Live: SQL Server' at the top) through its Grafana data source - read-only DMVs, runs only while this section is open."
def sqltab(title, sql, x, yv, w, h, desc, overrides=(), sort=None):
    table(title, [{"datasource": SQLDS, "refId": "A", "format": "table", "rawQuery": True, "editorMode": "code", "rawSql": sql}], x, yv, w, h,
          desc + " " + LIVE_DESC, None, list(overrides), sort=sort, into=live, ds=SQLDS)
STMT = ("LEFT(SUBSTRING(t.text, (r.statement_start_offset / 2) + 1, ((CASE r.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) "
        "ELSE r.statement_end_offset END - r.statement_start_offset) / 2) + 1), 500)")
sqltab("Running now", f"""SELECT r.session_id AS [Session], NULLIF(r.blocking_session_id, 0) AS [Blocked by], DB_NAME(r.database_id) AS [Database],
  r.status AS [Status], r.command AS [Command], r.wait_type AS [Wait type], r.wait_time / 1000.0 AS [Wait s],
  DATEDIFF(second, r.start_time, GETDATE()) AS [Elapsed s], r.cpu_time / 1000.0 AS [CPU s], r.logical_reads AS [Reads],
  r.granted_query_memory * 8 / 1024 AS [Grant MB], s.login_name AS [Login], s.host_name AS [Client], s.program_name AS [Program], {STMT} AS [Statement]
FROM sys.dm_exec_requests r JOIN sys.dm_exec_sessions s ON s.session_id = r.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) t
WHERE s.is_user_process = 1 AND r.session_id <> @@SPID
ORDER BY [Elapsed s] DESC""", 0, yy, 24, 9, "User requests executing now, longest first (like sp_WhoIsActive).",
       [ov("Blocked by", BG, TH((None, "orange"))), ov("Elapsed s", TXT, TH((None, "text"), (60, "orange"), (300, "red"))),
        ov("Statement", P("custom.width", 600))])
yy += 9
sqltab("Blocking - head blockers", """SELECT s.session_id AS [Head blocker], s.login_name AS [Login], s.host_name AS [Client], s.program_name AS [Program],
  s.status AS [Status], (SELECT COUNT(*) FROM sys.dm_exec_requests b WHERE b.blocking_session_id = s.session_id) AS [Directly blocking],
  (SELECT MAX(b.wait_time) FROM sys.dm_exec_requests b WHERE b.blocking_session_id = s.session_id) / 1000.0 AS [Longest wait s],
  s.open_transaction_count AS [Open tran], s.last_request_start_time AS [Last request], LEFT(t.text, 500) AS [Last statement]
FROM sys.dm_exec_sessions s
LEFT JOIN sys.dm_exec_connections c ON c.session_id = s.session_id
OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) t
WHERE s.session_id IN (SELECT blocking_session_id FROM sys.dm_exec_requests WHERE blocking_session_id > 0)
  AND s.session_id NOT IN (SELECT session_id FROM sys.dm_exec_requests WHERE blocking_session_id > 0)
ORDER BY [Directly blocking] DESC""", 0, yy, 24, 6,
       "Sessions at the head of a blocking chain. 'sleeping' with an open transaction = an application left a transaction open. Empty = no blocking.",
       [ov("Longest wait s", TXT, TH((None, "orange"), (300, "red"))), ov("Last statement", P("custom.width", 600))])
yy += 6
QS = ("SELECT TOP 25 ISNULL(DB_NAME(t.dbid), '(ad hoc)') AS [Database], qs.execution_count AS [Runs], "
      "qs.total_worker_time / 1000000.0 AS [Total CPU s], qs.total_worker_time / 1000.0 / qs.execution_count AS [Avg CPU ms], "
      "qs.total_elapsed_time / 1000.0 / qs.execution_count AS [Avg duration ms], qs.total_logical_reads / qs.execution_count AS [Avg reads], "
      "qs.last_execution_time AS [Last run], qs.creation_time AS [Cached since], "
      "LEFT(SUBSTRING(t.text, (qs.statement_start_offset / 2) + 1, ((CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) "
      "ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2) + 1), 500) AS [Statement] "
      "FROM sys.dm_exec_query_stats qs CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) t ORDER BY ")
sqltab("Top 25 statements by total CPU (plan cache)", QS + "qs.total_worker_time DESC", 0, yy, 24, 9,
       "Since each plan was cached (see 'Cached since') - cleared by restarts and memory pressure. For history over days use Query Store in SSMS.",
       [ov("Total CPU s", P("decimals", 1), GAUGE, P("color", {"mode": "continuous-GrYlRd"})), ov("Avg CPU ms", P("decimals", 1)),
        ov("Avg duration ms", P("decimals", 1)), ov("Statement", P("custom.width", 600))])
yy += 9
sqltab("Top 25 statements by logical reads (plan cache)", QS.replace("TOP 25", "TOP 25") + "qs.total_logical_reads DESC", 0, yy, 24, 9,
       "Heavy readers are usually missing an index or scanning too much.",
       [ov("Avg reads", GAUGE, P("color", {"mode": "continuous-GrYlRd"})), ov("Avg CPU ms", P("decimals", 1)),
        ov("Avg duration ms", P("decimals", 1)), ov("Total CPU s", P("decimals", 1)), ov("Statement", P("custom.width", 600))])
yy += 9
sqltab("Missing index suggestions (top 15)", """SELECT TOP 15 DB_NAME(d.database_id) AS [Database], d.statement AS [Table],
  CONVERT(decimal(18, 0), s.avg_total_user_cost * s.avg_user_impact * (s.user_seeks + s.user_scans)) AS [Benefit score],
  s.user_seeks + s.user_scans AS [Times wanted], s.avg_user_impact AS [Avg improvement %], s.last_user_seek AS [Last wanted],
  d.equality_columns AS [Equality columns], d.inequality_columns AS [Range columns], d.included_columns AS [Include]
FROM sys.dm_db_missing_index_group_stats s
JOIN sys.dm_db_missing_index_groups g ON g.index_group_handle = s.group_handle
JOIN sys.dm_db_missing_index_details d ON d.index_handle = g.index_handle
ORDER BY [Benefit score] DESC""", 0, yy, 24, 7, "SQL Server's own suggestions since restart - review before creating; overlapping suggestions are common.")
yy += 7
sqltab("Job failures - last 7 days", """SELECT TOP 100 j.name AS [Job], h.step_id AS [Step], h.step_name AS [Step name],
  DATEADD(second, (h.run_time / 10000) * 3600 + ((h.run_time / 100) % 100) * 60 + h.run_time % 100, CONVERT(datetime, CONVERT(char(8), h.run_date), 112)) AS [Ran at],
  LEFT(h.message, 800) AS [Message]
FROM msdb.dbo.sysjobhistory h JOIN msdb.dbo.sysjobs j ON j.job_id = h.job_id
WHERE h.run_status = 0 AND h.step_id > 0 AND h.run_date >= CONVERT(int, CONVERT(char(8), DATEADD(day, -7, GETDATE()), 112))
ORDER BY h.run_date DESC, h.run_time DESC""", 0, yy, 24, 8, "Failed job steps with SQL Server's error message.",
       [ov("Ran at", P("unit", "dateTimeAsLocal")), ov("Message", P("custom.width", 800))])
row("Live - running queries, blocking, top queries (pick the server in 'Live: SQL Server')", y, collapsed=True, inner=live)
y += 1

panels.append({"id": next(pid), "type": "text", "title": "About this dashboard", "gridPos": {"x": 0, "y": y, "w": 24, "h": 5},
    "options": {"mode": "markdown", "content":
    "**SQL Server monitoring (DBA POC - Grafana replacement for Datadog).** Metrics: `sql_exporter` pod in the `monitoring` namespace logs in to each instance "
    "every minute with the read-only `cabi_monitor` login (no agent on the SQL Servers) and reads DMVs: performance counters, waits, sessions, databases, file I/O, "
    "msdb backup history and SQL Agent jobs (every 5 min), Always On state. Kept in Prometheus with the other CABI metrics. Server list: `~/scripts/sql/sql-servers.txt`, "
    "applied with `install-sql-exporter.sh`. Windows side (CPU, disks, services, patching) comes from windows_exporter. "
    "**Live** section: direct read-only queries through Grafana data sources `SQL - <name>`, run only while open. "
    "**Alerts** (`cabi-mssql-alerts`, emailed to the DBA list): instance unreachable, database not online, Agent stopped, job failed, no full/diff backup in 26 h, "
    "full older than 8 days, log backup older than 4 h, log full and not reusable, volume under 10%, blocking over 5 min, deadlocks, CPU over 90% for 30 min, memory pressure, AG unhealthy."}})

dash = {"title": "SQL Server", "uid": "cabi-sqlserver", "tags": ["sql", "mssql", "dba", "databases", "cabi"],
    "description": "SQL Server instances (DBA POC): availability, workload, waits, memory, databases, backups, Agent jobs, AGs, live queries.",
    "timezone": "browser", "editable": True, "graphTooltip": 1, "refresh": "1m", "time": {"from": "now-24h", "to": "now"}, "schemaVersion": 39, "version": 1,
    "links": [{"title": "CABI dashboards", "type": "dashboards", "tags": ["cabi"], "asDropdown": True, "keepTime": True, "includeVars": False,
               "targetBlank": False, "icon": "external link", "tooltip": "", "url": ""}],
    "templating": {"list": [
        {"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus", "current": {"text": "Prometheus", "value": "Prometheus"},
         "hide": 2, "refresh": 1, "regex": "", "options": []},
        {"name": "env", "label": "Environment", "type": "query", "datasource": DS, "definition": 'label_values(up{job="mssql"}, env)',
         "query": {"query": 'label_values(up{job="mssql"}, env)', "refId": "env"}, "refresh": 2, "multi": True, "includeAll": True, "allValue": ".*",
         "sort": 1, "hide": 0, "options": [], "current": {"text": ["All"], "value": ["$__all"]}},
        {"name": "server", "label": "SQL Server", "type": "query", "datasource": DS, "definition": 'label_values(up{job="mssql",env=~"$env"}, server)',
         "query": {"query": 'label_values(up{job="mssql",env=~"$env"}, server)', "refId": "server"}, "refresh": 2, "multi": True, "includeAll": True,
         "allValue": ".*", "sort": 1, "hide": 0, "options": [], "current": {"text": ["All"], "value": ["$__all"]}},
        {"name": "host", "label": "Windows host", "type": "query", "datasource": DS, "definition": 'label_values(up{job="mssql",env=~"$env",server=~"$server"}, host)',
         "query": {"query": 'label_values(up{job="mssql",env=~"$env",server=~"$server"}, host)', "refId": "host"}, "refresh": 2, "multi": True, "includeAll": True,
         "allValue": ".*", "sort": 1, "hide": 2, "options": [], "current": {"text": ["All"], "value": ["$__all"]}},
        {"name": "jobs", "label": "Agent jobs", "type": "custom", "query": "Enabled : yes,All : .*", "current": {"text": "Enabled", "value": "yes"},
         "options": [], "hide": 0, "multi": False, "includeAll": False},
        {"name": "sqlds", "label": "Live: SQL Server", "type": "datasource", "query": args.mssql_type, "regex": "/^SQL - /", "refresh": 1, "hide": 0,
         "options": [], "current": {}}]},
    "annotations": {"list": []}, "panels": panels}
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "sqlserver-dashboard.json")
open(out, "w").write(json.dumps(dash, indent=2))
print(f"wrote {out}: {len(panels)} top-level panels, {len(live)} live panels")

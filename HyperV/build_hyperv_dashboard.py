"""Hyper-V dashboard (uid cabi-hyperv) - HQ cluster HVCluster (HQ-HV1-01/02) and Silwood AS-HV001/002 (Hyper-V Replica).
Data: cabi_hyperv_* from cabi-hyperv-textfile.ps1 (windows_exporter textfile, every 5 min).
Run: python3 build_hyperv_dashboard.py   -> hyperv-dashboard.json   then import to Archive and add to the NOC hub."""
import json
OUT = "hyperv-dashboard.json"
DS = {"type": "prometheus", "uid": "${datasource}"}
panels, pid = [], iter(range(1, 300))
HIDE = ["Time", "__name__", "job", "instance", "env", "site", "role_1"]


def t(expr, ref="A", table=False, instant=True, legend=""):
    d = {"datasource": DS, "expr": expr, "refId": ref, "instant": instant, "range": not instant, "legendFormat": legend}
    if table:
        d["format"] = "table"
    return d


def row(title, y):
    panels.append({"id": next(pid), "type": "row", "title": title, "collapsed": False, "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []})


def stat(title, expr, x, y, steps, unit="none", desc="", w=3, decimals=0, novalue="0"):
    panels.append({"id": next(pid), "type": "stat", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": 4},
        "targets": [t(expr)], "fieldConfig": {"defaults": {"unit": unit, "decimals": decimals, "noValue": novalue, "color": {"mode": "thresholds"},
        "thresholds": {"mode": "absolute", "steps": [{"color": c, "value": v} for v, c in steps]}}, "overrides": []},
        "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}, "colorMode": "background", "graphMode": "none",
                    "justifyMode": "center", "textMode": "value", "orientation": "auto", "wideLayout": True, "showPercentChange": False}})


def ov(name, *props): return {"matcher": {"id": "byName", "options": name}, "properties": list(props)}
def P(i, v): return {"id": i, "value": v}
def TH(*s): return P("thresholds", {"mode": "absolute", "steps": [{"color": c, "value": v} for v, c in s]})
BG = P("custom.cellOptions", {"type": "color-background", "mode": "basic"})
def MAP(*m): return P("mappings", [{"type": "value", "options": {str(k): {"text": txt, "color": col, "index": i} for i, (k, txt, col) in enumerate(m)}}])


def table(title, exprs, y, h, desc, rename, order=None, overrides=None, sort=None, hide=()):
    targets = [t(e, chr(65 + i), table=True) for i, e in enumerate(exprs)]
    tr = []
    if len(exprs) > 1:
        tr.append({"id": "merge", "options": {}})
    ex = {k: True for k in HIDE + list(hide)}
    tr.append({"id": "organize", "options": {"excludeByName": ex, "renameByName": rename,
                                             "indexByName": {k: i for i, k in enumerate(order or [])}}})
    if sort:
        tr.append({"id": "sortBy", "options": {"sort": [{"field": sort[0], "desc": sort[1]}]}})
    panels.append({"id": next(pid), "type": "table", "title": title, "description": desc, "datasource": DS,
        "gridPos": {"x": 0, "y": y, "w": 24, "h": h}, "targets": targets, "transformations": tr,
        "fieldConfig": {"defaults": {"custom": {"align": "auto", "filterable": True}, "noValue": "-"}, "overrides": overrides or []},
        "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": False}}})


def ts(title, expr, legend, y, unit, desc="", h=8):
    panels.append({"id": next(pid), "type": "timeseries", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": 0, "y": y, "w": 24, "h": h},
        "targets": [t(expr, instant=False, legend=legend)],
        "fieldConfig": {"defaults": {"unit": unit, "min": 0, "custom": {"drawStyle": "line", "lineWidth": 2, "fillOpacity": 8, "showPoints": "never", "spanNulls": True}}, "overrides": []},
        "options": {"legend": {"showLegend": True, "displayMode": "table", "placement": "right", "calcs": ["lastNotNull", "max"]}, "tooltip": {"mode": "multi", "sort": "desc"}}})


OKRED = [(None, "red"), (1, "green")]
ZERO_GOOD = [(None, "green"), (1, "red")]
ZERO_AMBER = [(None, "green"), (1, "orange")]
y = 0
# ------------------------------------------------------------------ overview
row("Hyper-V - Right now", y); y += 1
stat("Hosts reporting", 'count(time() - cabi_hyperv_last_run_timestamp < 900) or vector(0)', 0, y, [(None, "red"), (4, "green")],
     desc="Hyper-V hosts whose check script ran in the last 15 minutes (expect 4).")
stat("Cluster nodes up", 'sum(max by (node) (cabi_hyperv_cluster_node_up)) or vector(0)', 3, y, [(None, "red"), (2, "green")],
     desc="HVCluster nodes in state Up (expect 2).")
stat("CSV free (lowest)", 'min(cabi_hyperv_csv_free_bytes / cabi_hyperv_csv_size_bytes) * 100', 6, y, [(None, "red"), (7, "orange"), (15, "green")],
     unit="percent", desc="Free space on the fullest Cluster Shared Volume.", novalue="-")
stat("Cluster problems", '(count(max by (network) (cabi_hyperv_cluster_network_up) == 0) or vector(0)) + (sum(cabi_hyperv_cluster_resources_failed) or vector(0))'
     ' + (count(cabi_hyperv_csv_online == 0) or vector(0)) + (count(cabi_hyperv_csv_redirected == 1) or vector(0)) + (count(cabi_hyperv_cluster_witness_online == 0) or vector(0))',
     9, y, ZERO_GOOD, desc="Networks down + failed resources + CSVs offline or redirected + witness offline.")
stat("Cluster events (15m)", 'sum(cabi_hyperv_cluster_events_15m_total) or vector(0)', 12, y, ZERO_AMBER,
     desc="FailoverClustering errors and warnings in the System log of both nodes in the last 15 minutes.")
stat("Replication healthy", '(sum(cabi_hyperv_replication_ok{mode="Primary"}) or vector(0)) / (count(cabi_hyperv_replication_ok{mode="Primary"}) or vector(1)) * 100',
     15, y, [(None, "red"), (100, "green")], unit="percent", desc="Replicated VMs whose replication is Normal and Replicating (primary side).")
stat("Longest replica lag", 'max(time() - max by (vm) (cabi_hyperv_replication_last_timestamp))', 18, y, [(None, "green"), (1800, "orange"), (3600, "red")],
     unit="s", desc="Longest time since a replicated VM last replicated (freshest of the two hosts' views).", novalue="-")
stat("Checkpoint / VM issues", '(count((time() - cabi_hyperv_vm_checkpoint_oldest_timestamp) > 7*86400) or vector(0)) + (sum(cabi_hyperv_vm_orphan_avhdx) or vector(0)) + (count(cabi_hyperv_vm_heartbeat == 0) or vector(0))',
     21, y, ZERO_GOOD, desc="Checkpoints over 7 days + .avhdx disks with no checkpoint + running VMs with lost heartbeat.")
y += 4

# ------------------------------------------------------------------ cluster
row("Hyper-V - HQ cluster (HVCluster)", y); y += 1
table("Cluster nodes",['max by (cluster, node, state) (cabi_hyperv_cluster_node_up)'], y, 5,
      "Each node of the cluster. Paused = drained for maintenance; Down = not in the cluster.",
      {"cluster": "Cluster", "node": "Node", "state": "State", "Value": "Up"}, ["Node", "State", "Up", "Cluster"],
      [ov("Up", BG, MAP((1, "Up", "green"), (0, "NOT UP", "red")))]); y += 5
table("Cluster Shared Volumes", ['max by (csv, path, state, owner) (cabi_hyperv_csv_online)',
                                 'max by (csv, path) (cabi_hyperv_csv_size_bytes)',
                                 'max by (csv, path) (cabi_hyperv_csv_free_bytes)',
                                 'max by (csv, path) (cabi_hyperv_csv_free_bytes / cabi_hyperv_csv_size_bytes) * 100',
                                 'max by (csv, path) (cabi_hyperv_csv_redirected)'], y, 5,
      "Redirected = a node is sending disk I/O over the network because it lost its direct path to the SAN.",
      {"csv": "CSV", "path": "Path", "state": "State", "owner": "Owner", "Value #A": "Online", "Value #B": "Size",
       "Value #C": "Free", "Value #D": "Free %", "Value #E": "Redirected I/O"},
      ["CSV", "Path", "State", "Owner", "Online", "Size", "Free", "Free %", "Redirected I/O"],
      [ov("Online", BG, MAP((1, "Online", "green"), (0, "OFFLINE", "red"))), ov("Size", P("unit", "bytes")), ov("Free", P("unit", "bytes")),
       ov("Free %", P("unit", "percent"), P("decimals", 1), BG, TH((None, "red"), (7, "orange"), (15, "green"))),
       ov("Redirected I/O", BG, MAP((0, "No", "green"), (1, "YES", "orange")))]); y += 5
table("Cluster networks", ['max by (network, role, subnet, state) (cabi_hyperv_cluster_network_up)'], y, 6,
      "Role: Cluster = heartbeat only, ClusterAndClient = heartbeat + VM/management traffic, None = not used by the cluster (normally iSCSI).",
      {"network": "Network", "role": "Role", "subnet": "Subnet", "state": "State", "Value": "Up"}, ["Network", "Subnet", "Role", "State", "Up"],
      [ov("Up", BG, MAP((1, "Up", "green"), (0, "DOWN", "red")))]); y += 6
table("Network adapters per node (only ones not Up)", ['max by (node, network, adapter, state) (cabi_hyperv_cluster_netif_up) == 0'], y, 5,
      "Empty is good. Shows which node's NIC is the problem when a cluster network is down or flapping.",
      {"node": "Node", "network": "Network", "adapter": "Adapter", "state": "State"}, ["Node", "Network", "Adapter", "State"], hide=["Value"]); y += 5
table("Cluster events - last 15 minutes", ['sum by (node, id, level, message) (cabi_hyperv_cluster_events_15m)'], y, 6,
      "FailoverClustering errors/warnings from each node's System log. 1126/1127/1129/1130 = network down/flapping, 1135 = node removed, 1069 = resource failed, 5120/5142 = CSV paused/no longer accessible.",
      {"node": "Node", "id": "Event", "level": "Level", "message": "Message", "Value": "Count"}, ["Node", "Event", "Level", "Count", "Message"],
      [ov("Count", BG, TH((None, "orange")))], sort=("Count", True)); y += 6
table("Roles and resources not online", ['max by (group, type, owner, state) (cabi_hyperv_cluster_group_online{group!="Available Storage"}) < 1',
                                         'max by (resource, type, group, state) (cabi_hyperv_cluster_resource_problem)'], y, 6,
      "Clustered roles that are not Online (a VM role that is Offline is just a VM that is switched off) and resources that are Failed or stuck pending.",
      {"group": "Role / group", "type": "Type", "owner": "Owner", "state": "State", "resource": "Resource"}, ["Role / group", "Resource", "Type", "Owner", "State"],
      [ov("State", BG, MAP(("Failed", "Failed", "red"), ("Offline", "Offline", "text"), ("PartialOnline", "PartialOnline", "orange")))],
      hide=["Value #A", "Value #B"]); y += 6

# ------------------------------------------------------------------ replication
row("Hyper-V - Silwood replication (Hyper-V Replica)", y); y += 1
table("Replicated VMs", ['min by (host, vm, mode, partner, health, state) (cabi_hyperv_replication_health)',
                         'max by (host, vm, mode, partner) (time() - cabi_hyperv_replication_last_timestamp)',
                         'max by (host, vm, mode, partner) (cabi_hyperv_replication_frequency_seconds)',
                         'max by (host, vm, mode, partner) (cabi_hyperv_replication_missed)',
                         'max by (host, vm, mode, partner) (cabi_hyperv_replication_errors)',
                         'max by (host, vm, mode, partner) (cabi_hyperv_replication_pending_bytes)'], y, 8,
      "Each VM appears twice: on its primary host (where it runs) and on its replica host. Each host reports its own view of the last replication; the alert uses the more recent of the two. "
      "Missed / errors are counts since the replication statistics were last reset.",
      {"host": "Host", "vm": "VM", "mode": "Mode", "partner": "Partner", "health": "Health", "state": "State", "Value #A": "Status",
       "Value #B": "Last replicated", "Value #C": "Every", "Value #D": "Missed", "Value #E": "Errors", "Value #F": "Pending"},
      ["VM", "Host", "Mode", "Partner", "Status", "Health", "State", "Last replicated", "Every", "Missed", "Errors", "Pending"],
      [ov("Status", BG, MAP((2, "Normal", "green"), (1, "Warning", "orange"), (0, "CRITICAL", "red"), (-1, "Unknown", "text"))),
       ov("Last replicated", P("unit", "s"), BG, TH((None, "green"), (1800, "orange"), (3600, "red"))), ov("Every", P("unit", "s")),
       ov("Missed", BG, TH((None, "green"), (1, "orange"))), ov("Errors", BG, TH((None, "green"), (1, "red"))), ov("Pending", P("unit", "bytes"))],
      sort=("VM", False)); y += 8
ts("Time since last replication", 'time() - max by (vm) (cabi_hyperv_replication_last_timestamp)', "{{vm}}", y, "s",
   "Saw-tooth up to the replication interval (5 or 15 minutes) is normal. A line that keeps climbing = replication has stopped."); y += 8

# ------------------------------------------------------------------ checkpoints
row("Hyper-V - Checkpoints", y); y += 1
table("VMs with checkpoints or leftover .avhdx disks", ['max by (host, vm) (cabi_hyperv_vm_checkpoints) > 0',
                                                        'max by (host, vm, name, type) (time() - cabi_hyperv_vm_checkpoint_oldest_timestamp)',
                                                        'max by (host, vm) (cabi_hyperv_vm_orphan_avhdx) > 0'], y, 6,
      "Empty is good. Checkpoints older than 7 days should be deleted (they merge online). A .avhdx with no checkpoint means a merge did not finish - usually a failed Veeam backup.",
      {"host": "Host", "vm": "VM", "name": "Oldest checkpoint", "type": "Type", "Value #A": "Checkpoints", "Value #B": "Oldest age", "Value #C": "Orphaned .avhdx"},
      ["VM", "Host", "Checkpoints", "Oldest checkpoint", "Type", "Oldest age", "Orphaned .avhdx"],
      [ov("Oldest age", P("unit", "s"), BG, TH((None, "green"), (3 * 86400, "orange"), (7 * 86400, "red"))), ov("Orphaned .avhdx", BG, TH((None, "red")))]); y += 6

# ------------------------------------------------------------------ VMs
row("Hyper-V - Virtual machines", y); y += 1
table("All VMs", ['max by (host, vm, state, status, clustered) (cabi_hyperv_vm_info)',
                  'max by (host, vm) (cabi_hyperv_vm_heartbeat)',
                  'max by (host, vm) (cabi_hyperv_vm_cpu_percent)',
                  'max by (host, vm) (cabi_hyperv_vm_memory_assigned_bytes)',
                  'max by (host, vm) (cabi_hyperv_vm_uptime_seconds)'], y, 10,
      "Heartbeat: OK = guest responding; LOST = running but the guest is hung; n/a = off, or no integration services (e.g. a Linux VM without hyperv-daemons). "
      "Clustered False on HQ-HV1-01/02 = will not fail over.",
      {"host": "Host", "vm": "VM", "state": "State", "status": "Status", "clustered": "Clustered",
       "Value #B": "Heartbeat", "Value #C": "CPU", "Value #D": "Memory", "Value #E": "Up for"},
      ["VM", "Host", "State", "Clustered", "Heartbeat", "CPU", "Memory", "Up for", "Status"],
      [ov("State", BG, MAP(("Running", "Running", "green"), ("Off", "Off", "text"), ("Saved", "Saved", "orange"), ("Paused", "Paused", "red"))),
       ov("Heartbeat", BG, MAP((1, "OK", "green"), (0, "LOST", "red"), (-1, "n/a", "text"))),
       ov("Clustered", MAP(("True", "Yes", "green"), ("False", "No", "text"))),
       ov("CPU", P("unit", "percent")), ov("Memory", P("unit", "bytes")), ov("Up for", P("unit", "s"))],
      sort=("VM", False), hide=["Value #A"]); y += 10
ts("VM CPU", 'max by (vm) (cabi_hyperv_vm_cpu_percent)', "{{vm}}", y, "percent", "CPU use of each running VM (Hyper-V's own figure, 5-minute samples)."); y += 8

# ------------------------------------------------------------------ help
panels.append({"id": next(pid), "type": "row", "title": "How to read this tab", "collapsed": True, "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": [
    {"id": next(pid), "type": "text", "title": "", "gridPos": {"x": 0, "y": y + 1, "w": 24, "h": 7}, "options": {"mode": "markdown", "content":
     "**Source:** scheduled task *CABI Hyper-V textfile* on HQ-HV1-01, HQ-HV1-02, AS-HV001, AS-HV002 (every 5 min, read-only). "
     "Cluster facts come from whichever node owns the core cluster group.\n\n"
     "**Alerts** (to infra): node down/removed, CSV offline/redirected/low space, cluster network down or flapping, failed resource, witness offline, "
     "replication Critical / not Normal / lagging, checkpoint over 7 days, orphaned .avhdx, VM heartbeat lost.\n\n"
     "**Test by hand on a host:** `powershell -ExecutionPolicy Bypass -File C:\\ProgramData\\CABI\\windows_exporter\\cabi-hyperv-textfile.ps1 -Print`"}}]})

dash = {"title": "Hyper-V", "uid": "cabi-hyperv", "tags": ["hyperv", "infrastructure", "cabi"],
        "description": "Hyper-V cluster HVCluster (HQ) and Silwood Hyper-V Replica hosts: nodes, CSVs, networks, replication, checkpoints, VMs.",
        "timezone": "browser", "editable": True, "graphTooltip": 0, "refresh": "5m", "time": {"from": "now-24h", "to": "now"},
        "schemaVersion": 39, "version": 1, "links": [],
        "templating": {"list": [{"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus",
                                 "current": {"text": "Prometheus", "value": "Prometheus"}, "hide": 2, "refresh": 1, "regex": "", "options": []}]},
        "annotations": {"list": []}, "panels": panels}
open(OUT, "w").write(json.dumps(dash, indent=2))
print("panels", len(panels), "->", OUT)

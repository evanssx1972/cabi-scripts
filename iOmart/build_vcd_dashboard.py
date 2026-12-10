"""iOmart VMware Cloud Director dashboard (uid cabi-iomart-vcd) from vcd-metrics.py (job="vcd")."""
import json, os
DS = {"type": "prometheus", "uid": "${datasource}"}
J = 'job="vcd"'
panels, pid = [], iter(range(1, 200))

def tgt(expr, legend="", ref="A", table=False, instant=True):
    t = {"datasource": DS, "expr": expr, "legendFormat": legend, "refId": ref, "instant": instant, "range": not instant}
    if table: t["format"] = "table"
    return t
def steps(*s): return {"mode": "absolute", "steps": [{"color": c, "value": v} for v, c in s]}
def row(title, y):
    panels.append({"id": next(pid), "type": "row", "title": title, "collapsed": False, "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []})
def stat(title, expr, x, y, w=4, h=4, unit="none", th=None, desc="", mappings=None, decimals=0, no="no data"):
    panels.append({"id": next(pid), "type": "stat", "title": title, "description": desc, "datasource": DS,
        "gridPos": {"x": x, "y": y, "w": w, "h": h}, "targets": [tgt(expr)],
        "fieldConfig": {"defaults": {"unit": unit, "decimals": decimals, "noValue": no, "mappings": mappings or [],
                                     "color": {"mode": "thresholds"}, "thresholds": th or steps((None, "blue"))}, "overrides": []},
        "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}, "colorMode": "background",
                    "graphMode": "none", "justifyMode": "center", "textMode": "value", "orientation": "auto", "wideLayout": True}})
def gauge(title, exprs, x, y, w=8, h=7, desc=""):
    panels.append({"id": next(pid), "type": "bargauge", "title": title, "description": desc, "datasource": DS,
        "gridPos": {"x": x, "y": y, "w": w, "h": h}, "targets": [tgt(e, l, chr(65 + i)) for i, (e, l) in enumerate(exprs)],
        "fieldConfig": {"defaults": {"unit": "percent", "min": 0, "max": 100, "decimals": 0, "color": {"mode": "thresholds"},
                                     "thresholds": steps((None, "green"), (75, "orange"), (90, "red"))}, "overrides": []},
        "options": {"orientation": "horizontal", "displayMode": "gradient", "showUnfilled": True, "valueMode": "color",
                    "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}, "namePlacement": "left", "sizing": "auto"}})
def table(title, targets, x, y, w, h, organize, overrides=None, desc="", sort=None):
    panels.append({"id": next(pid), "type": "table", "title": title, "description": desc, "datasource": DS,
        "gridPos": {"x": x, "y": y, "w": w, "h": h}, "targets": targets,
        "transformations": [{"id": "merge", "options": {}}, {"id": "organize", "options": organize}],
        "fieldConfig": {"defaults": {"custom": {"align": "auto", "filterable": True}, "noValue": "-"}, "overrides": overrides or []},
        "options": {"showHeader": True, "cellHeight": "sm", "sortBy": sort or [], "footer": {"show": False, "reducer": ["sum"], "fields": ""}}})
def ov(name, **props):
    p = []
    for k, v in props.items():
        p.append({"id": {"unit": "unit", "decimals": "decimals", "width": "custom.width", "cell": "custom.cellOptions",
                         "mappings": "mappings", "thresholds": "thresholds", "color": "color", "links": "links"}[k], "value": v})
    return {"matcher": {"id": "byName", "options": name}, "properties": p}
def ts(title, expr, legend, x, y, w=12, h=8, unit="percent"):
    panels.append({"id": next(pid), "type": "timeseries", "title": title, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "targets": [tgt(expr, legend, instant=False)],
        "fieldConfig": {"defaults": {"unit": unit, "custom": {"lineWidth": 1, "fillOpacity": 8, "showPoints": "never"}}, "overrides": []},
        "options": {"legend": {"displayMode": "table", "placement": "right", "calcs": ["lastNotNull", "max"], "sortBy": "Last *", "sortDesc": True},
                    "tooltip": {"mode": "multi", "sort": "desc"}}})
UPDOWN = [{"type": "value", "options": {"1": {"text": "UP", "color": "green", "index": 0}, "0": {"text": "DOWN", "color": "red", "index": 1}}}]
COLOR_TEXT = {"type": "color-text"}; COLOR_BG = {"type": "color-background"}

# ---------------- overview ----------------
row("Overview", 0)
stat("VMs running", 'sum(vcd_vm_powered_on{%s})' % J, 0, 1, desc="Powered-on VMs in the iOmart organisation.")
stat("VMs total", 'count(vcd_vm_powered_on{%s})' % J, 4, 1)
stat("VMs off", 'count(vcd_vm_powered_on{%s} == 0) or vector(0)' % J, 8, 1, th=steps((None, "green"), (1, "blue")), desc="Powered off or suspended.")
stat("Edge gateways down", 'count(vcd_edge_up{%s} == 0) or vector(0)' % J, 12, 1, th=steps((None, "green"), (1, "red")))
stat("IPsec tunnels down", '(count(vcd_ipsec_tunnel_up{%s} == 0 and on (edge, tunnel) vcd_ipsec_enabled{%s} == 1) or vector(0))' % (J, J), 16, 1,
     th=steps((None, "green"), (1, "red")))
stat("Failed tasks (24h)", 'max(vcd_tasks_failed_24h{%s})' % J, 20, 1, th=steps((None, "green"), (1, "orange")))

# ---------------- quota ----------------
row("Quota and capacity (Org VDC allocation)", 5)
# iOmart VDC has no CPU/memory limit (pay-as-you-go: limits report 0), so show what's in use; % of limit only if one is ever set
stat("CPU in use (allocated to running VMs)", 'max(vcd_vdc_cpu_used_mhz{%s}) * 1e6' % J, 0, 6, w=4, h=7, unit="hertz", decimals=0,
     desc="CPU allocated to powered-on VMs in the VDC. The VDC has no CPU limit (pay-as-you-go), so there is no % of quota.")
stat("Memory in use", 'max(vcd_vdc_memory_used_mb{%s}) * 1048576' % J, 4, 6, w=4, h=7, unit="bytes", decimals=0,
     desc="Memory allocated to powered-on VMs. No memory limit is set on the VDC.")
stat("Storage used", 'max(vcd_vdc_storage_used_mb{%s}) * 1048576' % J, 8, 6, w=4, h=3, unit="bytes", decimals=1)
stat("Storage quota", 'max(vcd_vdc_storage_limit_mb{%s}) * 1048576' % J, 8, 9, w=4, h=4, unit="bytes", decimals=1)
gauge("Storage used per policy", [('100 * vcd_storage_policy_used_mb{%s} / (vcd_storage_policy_limit_mb{%s} > 0)' % (J, J), "{{vdc}} · {{policy}}"),
                                   ('100 * vcd_vdc_cpu_used_mhz{%s} / (vcd_vdc_cpu_limit_mhz{%s} > 0)' % (J, J), "CPU · {{vdc}}"),
                                   ('100 * vcd_vdc_memory_used_mb{%s} / (vcd_vdc_memory_limit_mb{%s} > 0)' % (J, J), "Memory · {{vdc}}")], 12, 6, w=12,
      desc="Each storage policy against its limit (alerts at 85%). CPU and memory rows appear only if iOmart sets a limit on the VDC.")
table("Allocation detail", [
        tgt('max by (vdc, allocation, status) (vcd_vdc_info{%s})' % J, ref="A", table=True),
        tgt('max by (vdc) (vcd_vdc_cpu_used_mhz{%s}) / 1000' % J, ref="B", table=True),
        tgt('max by (vdc) (vcd_vdc_cpu_limit_mhz{%s}) / 1000' % J, ref="C", table=True),
        tgt('max by (vdc) (vcd_vdc_memory_used_mb{%s}) / 1024' % J, ref="D", table=True),
        tgt('max by (vdc) (vcd_vdc_memory_limit_mb{%s}) / 1024' % J, ref="E", table=True),
        tgt('max by (vdc) (vcd_vdc_storage_used_mb{%s}) / 1024' % J, ref="F", table=True),
        tgt('max by (vdc) (vcd_vdc_storage_limit_mb{%s}) / 1024' % J, ref="G", table=True)], 0, 13, 24, 5,
      {"excludeByName": {"Time": True, "Value #A": True},
       "renameByName": {"vdc": "VDC", "allocation": "Allocation model", "status": "Status", "Value #B": "CPU used (GHz)", "Value #C": "CPU limit (GHz)",
                        "Value #D": "Memory used (GB)", "Value #E": "Memory limit (GB)", "Value #F": "Storage used (GB)", "Value #G": "Storage limit (GB)"}},
      overrides=[ov(n, decimals=1) for n in ["CPU used (GHz)", "CPU limit (GHz)", "Memory used (GB)", "Memory limit (GB)"]] +
                [ov(n, decimals=0) for n in ["Storage used (GB)", "Storage limit (GB)"]])

# ---------------- VMs ----------------
row("VMs and vApps", 18)
table("VMs", [
        tgt('max by (vm, vapp, vdc, status, os, ip) (vcd_vm_info{%s})' % J, ref="A", table=True),
        tgt('max by (vm, vapp) (vcd_vm_powered_on{%s})' % J, ref="B", table=True),
        tgt('max by (vm, vapp) (vcd_vm_cpus{%s})' % J, ref="C", table=True),
        tgt('max by (vm, vapp) (vcd_vm_memory_mb{%s}) / 1024' % J, ref="D", table=True),
        tgt('max by (vm, vapp) (vcd_vm_storage_mb{%s}) / 1024' % J, ref="E", table=True),
        tgt('max by (vm, vapp) (vcd_vm_metric{%s,metric="cpu.usage.average"})' % J, ref="F", table=True),
        tgt('max by (vm, vapp) (vcd_vm_metric{%s,metric="mem.usage.average"})' % J, ref="G", table=True)], 0, 19, 24, 12,
      {"excludeByName": {"Time": True, "Value #A": True},
       "indexByName": {"vm": 0, "vapp": 1, "Value #B": 2, "Value #C": 3, "Value #D": 4, "Value #E": 5, "Value #F": 6, "Value #G": 7, "os": 8, "ip": 9, "vdc": 10, "status": 11},
       "renameByName": {"vm": "VM", "vapp": "vApp", "vdc": "VDC", "status": "VCD status", "os": "Guest OS", "ip": "IP", "Value #B": "Power",
                        "Value #C": "vCPU", "Value #D": "Memory (GB)", "Value #E": "Disk (GB)", "Value #F": "CPU %", "Value #G": "Memory %"}},
      overrides=[ov("Power", mappings=[{"type": "value", "options": {"1": {"text": "On", "color": "green", "index": 0}, "0": {"text": "Off", "color": "#5a5f6a", "index": 1}}}],
                    cell=COLOR_BG, width=70),
                 ov("CPU %", unit="percent", decimals=0, cell={"type": "gauge", "mode": "basic"}, color={"mode": "thresholds"},
                    thresholds=steps((None, "green"), (75, "orange"), (90, "red"))),
                 ov("Memory %", unit="percent", decimals=0, cell={"type": "gauge", "mode": "basic"}, color={"mode": "thresholds"},
                    thresholds=steps((None, "green"), (80, "orange"), (95, "red"))),
                 ov("Memory (GB)", decimals=0), ov("Disk (GB)", decimals=0), ov("vCPU", width=60)],
      desc="Every VM in the organisation. CPU % and Memory % are VCD's current readings (powered-on VMs only).",
      sort=[{"displayName": "VM", "desc": False}])
ts("VM CPU %", 'max by (vm) (vcd_vm_metric{%s,metric="cpu.usage.average"})' % J, "{{vm}}", 0, 31)
ts("VM memory %", 'max by (vm) (vcd_vm_metric{%s,metric="mem.usage.average"})' % J, "{{vm}}", 12, 31)
table("vApps", [tgt('max by (vapp, vdc, status) (vcd_vapp_info{%s})' % J, ref="A", table=True),
                tgt('max by (vapp) (vcd_vapp_vms{%s})' % J, ref="B", table=True)], 0, 39, 12, 7,
      {"excludeByName": {"Time": True, "Value #A": True}, "renameByName": {"vapp": "vApp", "vdc": "VDC", "status": "Status", "Value #B": "VMs"}},
      overrides=[ov("Status", mappings=[{"type": "value", "options": {"POWERED_ON": {"color": "green", "index": 0}}},
                                        {"type": "regex", "options": {"pattern": "(?!POWERED_ON).*", "result": {"color": "orange", "index": 1}}}], cell=COLOR_TEXT)])
table("Storage policies", [tgt('max by (vdc, policy) (vcd_storage_policy_used_mb{%s}) / 1024' % J, ref="A", table=True),
                           tgt('max by (vdc, policy) (vcd_storage_policy_limit_mb{%s}) / 1024' % J, ref="B", table=True),
                           tgt('100 * max by (vdc, policy) (vcd_storage_policy_used_mb{%s}) / max by (vdc, policy) (vcd_storage_policy_limit_mb{%s} > 0)' % (J, J), ref="C", table=True)],
      12, 39, 12, 7, {"excludeByName": {"Time": True}, "renameByName": {"vdc": "VDC", "policy": "Policy", "Value #A": "Used (GB)", "Value #B": "Limit (GB)", "Value #C": "Used %"}},
      overrides=[ov("Used (GB)", decimals=0), ov("Limit (GB)", decimals=0),
                 ov("Used %", unit="percent", decimals=0, cell={"type": "gauge", "mode": "basic"}, color={"mode": "thresholds"},
                    thresholds=steps((None, "green"), (75, "orange"), (85, "red")))])

# ---------------- network ----------------
row("Edge gateways and VPNs (iOmart NSX)", 46)
table("Edge gateways", [tgt('max by (edge, vdc, status, ha) (vcd_edge_info{%s})' % J, ref="A", table=True),
                        tgt('max by (edge) (vcd_edge_up{%s})' % J, ref="B", table=True)], 0, 47, 10, 6,
      {"excludeByName": {"Time": True, "Value #A": True}, "renameByName": {"edge": "Edge gateway", "vdc": "VDC", "status": "VCD status", "ha": "HA", "Value #B": "Health"}},
      overrides=[ov("Health", mappings=UPDOWN, cell=COLOR_BG, width=80)])
table("IPsec tunnels (iOmart end)", [tgt('max by (edge, tunnel, remote) (vcd_ipsec_tunnel_up{%s})' % J, ref="A", table=True),
                                     tgt('max by (edge, tunnel, remote) (vcd_ipsec_enabled{%s})' % J, ref="B", table=True)], 10, 47, 14, 6,
      {"excludeByName": {"Time": True}, "renameByName": {"edge": "Edge gateway", "tunnel": "Tunnel", "remote": "Remote peer", "Value #A": "Status", "Value #B": "Enabled"}},
      overrides=[ov("Status", mappings=UPDOWN, cell=COLOR_BG, width=80),
                 ov("Enabled", mappings=[{"type": "value", "options": {"1": {"text": "yes", "index": 0}, "0": {"text": "no", "color": "#5a5f6a", "index": 1}}}], width=80)],
      desc="Tunnel status as Cloud Director reports it. The FortiGate end is on the Network Map.")

# ---------------- tasks / events ----------------
row("Tasks and events", 53)
table("Failed tasks (last 24 hours)", [tgt('max by (task, object, owner, details) (vcd_task_failed_timestamp{%s}) * 1000' % J, ref="A", table=True)], 0, 54, 14, 8,
      {"excludeByName": {"Time": True}, "indexByName": {"Value": 0, "task": 1, "object": 2, "owner": 3, "details": 4},
       "renameByName": {"Value": "Started", "task": "Task", "object": "Object", "owner": "By", "details": "Details"}},
      overrides=[ov("Started", unit="dateTimeAsLocal", width=160)], sort=[{"displayName": "Started", "desc": True}])
table("Audit events (last 24 hours)", [tgt('sum by (event_type, event_status) (vcd_audit_events_24h{%s})' % J, ref="A", table=True)], 14, 54, 10, 8,
      {"excludeByName": {"Time": True}, "renameByName": {"event_type": "Event", "event_status": "Result", "Value": "Count"}},
      overrides=[ov("Result", mappings=[{"type": "value", "options": {"FAILURE": {"color": "red", "index": 0}, "SUCCESS": {"color": "green", "index": 1}}}], cell=COLOR_TEXT, width=90),
                 ov("Count", width=70)], sort=[{"displayName": "Count", "desc": True}],
      desc="Needs the 'View audit log' right on the API user; empty if iOmart hasn't granted it.")
stat("Tasks running now", 'max(vcd_tasks_running{%s})' % J, 0, 62, w=6, h=3)
stat("Data last read", 'time() - max(vcd_collector_last_run_timestamp{%s})' % J, 6, 62, w=6, h=3, unit="s",
     th=steps((None, "green"), (900, "orange"), (1800, "red")))
stat("Collector errors", 'max(vcd_collector_errors{%s})' % J, 12, 62, w=6, h=3, th=steps((None, "green"), (1, "orange")),
     desc="API calls that failed on the last run (e.g. a right the API user doesn't have). Run ./install-vcd-collector.sh --test for detail.")
stat("API version", 'max by (version) (vcd_api_version_info{%s})' % J, 18, 62, w=6, h=3)
panels[-1]["options"]["textMode"] = "name"; panels[-1]["targets"][0]["legendFormat"] = "{{version}}"

dash = {"title": "iOmart Cloud Director", "uid": "cabi-iomart-vcd", "tags": ["vmware", "iomart", "vcd", "cabi"],
    "description": "iOmart VMware Cloud Director tenant: quota, VMs, vApps, edge gateways, IPsec and tasks. Read every 5 minutes.",
    "timezone": "browser", "editable": True, "graphTooltip": 1, "refresh": "1m", "time": {"from": "now-24h", "to": "now"},
    "schemaVersion": 39, "version": 1,
    "links": [{"title": "CABI dashboards", "type": "dashboards", "tags": ["cabi"], "asDropdown": True, "keepTime": True, "includeVars": False,
               "targetBlank": False, "icon": "external link", "tooltip": "", "url": ""}],
    "templating": {"list": [{"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus",
                             "current": {"text": "Prometheus", "value": "Prometheus"}, "hide": 2, "refresh": 1, "regex": "", "options": []}]},
    "annotations": {"list": []}, "panels": panels}
out = os.environ.get("OUT", "vcd-dashboard.json")
open(out, "w").write(json.dumps(dash, indent=2)); print("wrote", out, len(panels), "panels")

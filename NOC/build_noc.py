import json, yaml
# ---------------------------------------------------------------- area mapping (one place; used by the recording rule and the table)
# order = most general first; later entries win. (pattern on alertname unless 'label' given)
AREAS = [
 ("Other",      "alertname", ".*"),
 ("Kubernetes", "alertname", "(Kube|Node|etcd|Etcd|CPUThrottling|TargetDown|Prometheus|Alertmanager|CoreDNS|Config|Longhorn|CertManager|Cabi|K8s|Capacity|Cluster|RabbitMQ|Rabbitmq|Nginx|NGINX|Seq|AppStopped|Pod|Container|Job|CronJob|Deployment|StatefulSet|DaemonSet|PersistentVolume|Health).*"),
 ("Websites",   "alertname", ".*(Website|Site|Probe|Ssl|SSL|Certificate|Cert|Uptime|Blackbox).*"),
 ("AKS",        "alertname", "(AKS|Aks).*"),
 ("AKS",        "cluster",   "aks.*"),
 ("Windows",    "alertname", "(Windows|AD[A-Z]|DC[A-Z]|DomainController).*"),
 ("Storage & VMware", "alertname", "(VMware|Vmware|Datastore|ESXi|Esxi|VCenter|Vcenter|ME5|SC[A-Z]).*"),
 ("Network",    "alertname", "(WUG|Wug|WhatsUp|Whatsup|FortiGate|FortiSwitch|FortiAP|VMwareVcdEdge|VMwareVcdIpsec).*"),
 ("Backups",    "alertname", ".*(Backup|Veeam|Snapshot).*"),
 ("Security",   "alertname", "(Ms|MS|Defender|SecureScore|Faz|FAZ|FortiClient|Ems|EMS|Tv1|TV1|Trend|Nessus|Kev|KEV|Risky|Intune).*"),
 ("Security",   "team",      "security"),
 ("Helpdesk",   "alertname", "Freshservice.*"),
 ("Helpdesk",   "team",      "helpdesk"),
 ("Monitoring feeds", "alertname", ".*(CollectorDown|CollectorStale|Collector).*"),
]
EXCL = 'alertname!~"Watchdog|InfoInhibitor"'
expr = f'ALERTS{{alertstate="firing",{EXCL}}}'
for area, lab, rx in AREAS:
    expr = f'label_replace({expr}, "area", "{area}", "{lab}", "{rx}")'
rules = {"apiVersion":"monitoring.coreos.com/v1","kind":"PrometheusRule",
 "metadata":{"name":"cabi-noc","namespace":"monitoring","labels":{"release":"prom-stack"}},
 "spec":{"groups":[{"name":"cabi.noc","interval":"30s","rules":[
   {"record":"cabi:noc_alerts","expr":expr},
   {"record":"cabi:noc_alerts:severity","expr":'(cabi:noc_alerts{severity="critical"} * 2) or (cabi:noc_alerts{severity="warning"} * 1) or (cabi:noc_alerts * 0)'}]}]}}
open('cabi-noc-rules.yaml','w').write("# NOC dashboard: firing CABI alerts with an 'area' label (from the alert name / team), and a severity score 0 info, 1 warning, 2 critical.\n# Apply: kubectl apply -f cabi-noc-rules.yaml\n" + yaml.safe_dump(rules, sort_keys=False, width=10000))

# ---------------------------------------------------------------- dashboard
PROM={"type":"prometheus","uid":"PBFA97CFB590B2093"}
AM={"type":"yesoreyeram-infinity-datasource","uid":"cabi-alertmanager-infinity"}
AMURL="http://prom-stack-kube-prometheus-alertmanager.monitoring.svc:9093/api/v2/alerts?active=true&silenced=true&inhibited=true&unprocessed=false"
P=[]; n=[0]
def nid(): n[0]+=1; return n[0]
SEVMAP=[{"type":"value","options":{"0":{"text":"OK","color":"green","index":0},"1":{"text":"WARNING","color":"orange","index":1},"2":{"text":"CRITICAL","color":"red","index":2}}}]
def stat(title,expr,x,y,w,h,steps,link=None,mappings=None,desc="",ds=PROM,target=None,unit="none",size=None):
    p={"id":nid(),"type":"stat","title":title,"description":desc,"datasource":ds,"gridPos":{"x":x,"y":y,"w":w,"h":h},
       "targets":[target or {"refId":"A","datasource":ds,"expr":expr,"instant":True}],
       "fieldConfig":{"defaults":{"unit":unit,"decimals":0,"noValue":"0","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":steps},"mappings":mappings or [],
          **({"links":[{"title":f"Open {title}","url":link,"oneClick":True}]} if link else {})},"overrides":[]},
       "options":{"colorMode":"background","graphMode":"none","textMode":"value","justifyMode":"center","reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False},
          **({"text":{"titleSize":size[0],"valueSize":size[1]}} if size else {})}}
    P.append(p); return p
G=[{"color":"green","value":None},{"color":"orange","value":1},{"color":"red","value":2}]
# header row
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":0,"w":8,"h":4},"options":{"mode":"markdown","content":
 "## CABI IT Operations - NOC\nLive view of **firing alerts** from every monitored system. Green = nothing firing, amber = warning, red = critical. "
 "Click an area to open its dashboard. Acknowledge an alert by silencing it in Alertmanager. [Runbook](https://claude.ai/artifact/CDstj72Qhyew2cRnBStPYJ) · [All alerts](/d/cabi-alerts)"}})
red=[{"color":"green","value":None},{"color":"red","value":1}]
amb=[{"color":"green","value":None},{"color":"orange","value":1}]
stat("Critical",'count(cabi:noc_alerts{severity="critical"}) or vector(0)',8,0,3,4,red,desc="Critical alerts firing now - act immediately.",size=(16,52))
stat("Warnings",'count(cabi:noc_alerts{severity="warning"}) or vector(0)',11,0,3,4,amb,desc="Warning alerts firing now - deal with today.",size=(16,52))
stat("Acknowledged",None,14,0,3,4,[{"color":"blue","value":None}],ds=AM,desc="Alerts silenced (acknowledged) or inhibited in Alertmanager - someone is on them.",
     target={"refId":"A","datasource":AM,"type":"json","source":"url","parser":"backend","format":"table","url":AMURL,"url_options":{"method":"GET","data":""},"root_selector":"",
             "columns":[{"selector":"status.state","text":"state","type":"string"}],"filters":[],"filterExpression":"state == 'suppressed'"},size=(16,52))
stat("Websites down",'count(probe_success == 0) or vector(0)',17,0,3,4,red,link="/d/cabi-overview",desc="Internal sites failing their blackbox check right now.",size=(16,52))
stat("Feeds down",'count(cabi:noc_alerts{area="Monitoring feeds"}) or vector(0)',20,0,4,4,red,desc="Collectors not reporting. While a feed is down, that system's tiles can't be trusted.",size=(16,52))
# area status strip
areas=[("Kubernetes","/d/cabi-k8s-health"),("AKS","/d/cabi-aks-health"),("Websites","/d/cabi-uptimerobot"),("Windows","/d/cabi-windows"),
       ("Storage & VMware","/d/cabi-vmware"),("Network","/d/cabi-network-hq"),("Backups","/d/cabi-backups"),("Security","/d/cabi-ms-security"),
       ("Helpdesk","/d/cabi-freshservice"),("Monitoring feeds","/d/cabi-alerts"),("Other","/d/cabi-alerts")]
# two rows of 6 / 5 tiles, area name shown inside the tile (readable on a wall screen)
for i,(a,l) in enumerate(areas):
    row, col = divmod(i, 6); ww = 4
    p = stat("",f'max(cabi:noc_alerts:severity{{area="{a}"}}) or vector(0)',col*ww,4+row*3,ww*2 if i==len(areas)-1 else ww,3,G,link=l,mappings=SEVMAP,desc=f"Worst firing alert in {a}. Click to open its dashboard.",size=(18,26))
    p["targets"][0]["legendFormat"] = a
    p["options"]["textMode"] = "value_and_name"
    p["fieldConfig"]["defaults"]["links"][0]["title"] = f"Open {a}"
# firing now (Alertmanager, with summary + acknowledged)
amap=[]
order=[("Monitoring feeds",".*Collector.*"),("Helpdesk","Freshservice.*"),
       ("Security","(Ms|MS|Defender|SecureScore|Faz|FAZ|FortiClient|Ems|EMS|Tv1|TV1|Trend|Nessus|Kev|KEV|Risky|Intune).*"),
       ("Backups",".*(Backup|Veeam|Snapshot).*"),("Network","(WUG|Wug|WhatsUp|Whatsup|FortiGate|FortiSwitch|FortiAP|VMwareVcdEdge|VMwareVcdIpsec).*"),
       ("Storage & VMware","(VMware|Vmware|Datastore|ESXi|Esxi|VCenter|Vcenter|ME5|SC[A-Z]).*"),("Windows","(Windows|AD[A-Z]|DC[A-Z]|DomainController).*"),("AKS","(AKS|Aks).*"),
       ("Websites",".*(Website|Site|Probe|Ssl|SSL|Certificate|Cert|Uptime|Blackbox).*"),
       ("Kubernetes","(Kube|Node|etcd|Etcd|CPUThrottling|TargetDown|Prometheus|Alertmanager|CoreDNS|Config|Longhorn|CertManager|Cabi|K8s|Capacity|Cluster|RabbitMQ|Rabbitmq|Nginx|NGINX|Seq|AppStopped|Pod|Container|Job|CronJob|Deployment|StatefulSet|DaemonSet|PersistentVolume|Health).*"),
       ("Other",".*")]
for i,(a,rx) in enumerate(order): amap.append({"type":"regex","options":{"pattern":f"^{rx}$","result":{"text":a,"index":i}}})
cols=[("labels.severity","severity"),("labels.alertname","area"),("labels.alertname","alertname"),("annotations.summary","summary"),
      ("startsAt","startsAt"),("status.state","state"),("labels.team","team"),("labels.instance","instance")]
P.append({"id":nid(),"type":"table","title":"Firing now","datasource":AM,"gridPos":{"x":0,"y":10,"w":24,"h":12},
  "description":"Every firing warning and critical alert, critical first, from Alertmanager. 'Acknowledged' = silenced or inhibited. Info alerts are left out (dashboard only).",
  "targets":[{"refId":"A","datasource":AM,"type":"json","source":"url","parser":"backend","format":"table","url":AMURL,"url_options":{"method":"GET","data":""},"root_selector":"",
     "columns":[{"selector":s,"text":t,"type":"timestamp" if t=="startsAt" else "string"} for s,t in cols],"filters":[],
     "filterExpression":"alertname != 'Watchdog' && alertname != 'InfoInhibitor' && severity != 'info' && severity != 'none'"}],
  "transformations":[{"id":"organize","options":{"excludeByName":{},"indexByName":{"severity":0,"area":1,"alertname":2,"summary":3,"startsAt":4,"state":5,"team":6,"instance":7},
     "renameByName":{"severity":"Severity","area":"Area","alertname":"Alert","summary":"What's wrong","startsAt":"Firing since","state":"Status","team":"Team","instance":"Instance"}}}],
  "options":{"showHeader":True,"cellHeight":"md","sortBy":[{"displayName":"Severity","desc":False}],"footer":{"show":False}},
  "fieldConfig":{"defaults":{"custom":{"filterable":True,"align":"left"},"noValue":"Nothing firing"},"overrides":[
    {"matcher":{"id":"byName","options":"Severity"},"properties":[{"id":"custom.width","value":110},{"id":"custom.cellOptions","value":{"type":"color-background","mode":"basic"}},
       {"id":"mappings","value":[{"type":"value","options":{"critical":{"text":"CRITICAL","color":"red","index":0},"warning":{"text":"WARNING","color":"orange","index":1}}}]}]},
    {"matcher":{"id":"byName","options":"Area"},"properties":[{"id":"custom.width","value":150},{"id":"mappings","value":amap}]},
    {"matcher":{"id":"byName","options":"Alert"},"properties":[{"id":"custom.width","value":230}]},
    {"matcher":{"id":"byName","options":"Firing since"},"properties":[{"id":"unit","value":"dateTimeFromNow"},{"id":"custom.width","value":130}]},
    {"matcher":{"id":"byName","options":"Status"},"properties":[{"id":"custom.width","value":130},{"id":"custom.cellOptions","value":{"type":"color-text"}},
       {"id":"mappings","value":[{"type":"value","options":{"suppressed":{"text":"Acknowledged","color":"blue","index":0},"active":{"text":"Needs action","color":"red","index":1}}}]}]},
    {"matcher":{"id":"byName","options":"Team"},"properties":[{"id":"custom.width","value":100},{"id":"noValue","value":" "}]},
    {"matcher":{"id":"byName","options":"Instance"},"properties":[{"id":"custom.width","value":180},{"id":"noValue","value":" "}]}]}})
# last 24h: alert load by area (stacked bars) + which alerts fired most
P.append({"id":nid(),"type":"timeseries","title":"Last 24 hours - firing alerts by area","datasource":PROM,"gridPos":{"x":0,"y":22,"w":10,"h":10},
  "description":"How many warning/critical alerts were firing in each area over the last 24 hours (30-minute bars). A tall bar = a busy period; hover for the breakdown.",
  "targets":[{"refId":"A","datasource":PROM,"expr":'count by (area) (cabi:noc_alerts{severity=~"critical|warning"})',"legendFormat":"{{area}}","interval":"30m"}],
  "fieldConfig":{"defaults":{"unit":"short","decimals":0,"min":0,"custom":{"drawStyle":"bars","fillOpacity":80,"lineWidth":1,"stacking":{"mode":"normal"},"barAlignment":0,"showPoints":"never"}},"overrides":[]},
  "options":{"legend":{"displayMode":"list","placement":"bottom"},"tooltip":{"mode":"multi","sort":"desc"}}})
Q='ALERTS{alertstate="firing",severity=~"critical|warning",alertname!~"Watchdog|InfoInhibitor"}'
Qc=Q.replace('severity=~"critical|warning"','severity="critical"'); Qw=Q.replace('severity=~"critical|warning"','severity="warning"')
P.append({"id":nid(),"type":"table","title":"Last 24 hours - alerts that fired","datasource":PROM,"gridPos":{"x":10,"y":22,"w":8,"h":10},
  "description":"Every warning/critical alert that fired in the last 24 hours: worst severity, how many hours it was firing, and the most things affected at once. Long-running ones at the top are the ones to fix or tune.",
  "targets":[{"refId":"A","datasource":PROM,"expr":f'(max by (alertname) (max_over_time((max by (alertname) ({Qc}))[24h:5m])) * 2) or max by (alertname) (max_over_time((max by (alertname) ({Qw}))[24h:5m]))',"instant":True,"format":"table"},
             {"refId":"B","datasource":PROM,"expr":f'count_over_time((max by (alertname) ({Q}))[24h:5m]) * 5 / 60',"instant":True,"format":"table"},
             {"refId":"C","datasource":PROM,"expr":f'max_over_time((count by (alertname) ({Q}))[24h:5m])',"instant":True,"format":"table"}],
  "transformations":[{"id":"merge","options":{}},{"id":"organize","options":{"excludeByName":{"Time":True},"indexByName":{"Value #A":0,"alertname":1,"Value #B":2,"Value #C":3},
     "renameByName":{"Value #A":"Worst","alertname":"Alert","Value #B":"Hours firing","Value #C":"Max affected"}}}],
  "options":{"showHeader":True,"cellHeight":"sm","sortBy":[{"displayName":"Hours firing","desc":True}],"footer":{"show":False}},
  "fieldConfig":{"defaults":{"custom":{"align":"left","filterable":True},"noValue":"Nothing fired"},"overrides":[
    {"matcher":{"id":"byName","options":"Worst"},"properties":[{"id":"custom.width","value":90},{"id":"custom.cellOptions","value":{"type":"color-background","mode":"basic"}},
       {"id":"mappings","value":[{"type":"value","options":{"2":{"text":"CRITICAL","color":"red","index":0},"1":{"text":"WARNING","color":"orange","index":1}}}]}]},
    {"matcher":{"id":"byName","options":"Hours firing"},"properties":[{"id":"decimals","value":1},{"id":"custom.width","value":100}]},
    {"matcher":{"id":"byName","options":"Max affected"},"properties":[{"id":"decimals","value":0},{"id":"custom.width","value":100}]}]}})
# feeds
P.append({"id":nid(),"type":"table","title":"Monitoring feeds","datasource":PROM,"gridPos":{"x":18,"y":22,"w":6,"h":10},
  "description":"Time since each collector last pushed data. Red over 1 hour (Nessus and the hourly laptop/server estate feeds are not listed - see the estate tiles). A stale feed means that system's tiles are out of date.",
  "targets":[{"refId":"A","datasource":PROM,"expr":'max by (job) (time() - push_time_seconds{job!~"nessus|laptops|servers|"})',"instant":True,"format":"table"}],
  "transformations":[{"id":"organize","options":{"excludeByName":{"Time":True},"renameByName":{"job":"Feed","Value":"Last data"}}}],
  "options":{"showHeader":True,"cellHeight":"sm","sortBy":[{"displayName":"Last data","desc":True}]},
  "fieldConfig":{"defaults":{"custom":{"align":"left"}},"overrides":[{"matcher":{"id":"byName","options":"Last data"},"properties":[{"id":"unit","value":"dtdurations"},
     {"id":"custom.cellOptions","value":{"type":"color-text"}},{"id":"color","value":{"mode":"thresholds"}},
     {"id":"thresholds","value":{"mode":"absolute","steps":[{"color":"green","value":None},{"color":"orange","value":1200},{"color":"red","value":3600}]}}]}]}})

# ---- Laptop / Server Estate health (added 21 Nov 2026)
y0 = max(p["gridPos"]["y"] + p["gridPos"]["h"] for p in P)
def etile(name, expr, x, y, w, steps, desc, link, unit="short", novalue="0"):
    p = stat("", expr, x, y, w, 4, steps, link=link, desc=desc, unit=unit, size=(16,32))
    p["targets"][0]["legendFormat"] = name; p["options"]["textMode"] = "value_and_name"
    p["fieldConfig"]["defaults"]["noValue"] = novalue
    if link: p["fieldConfig"]["defaults"]["links"][0]["title"] = f"Open {name}"
z = lambda e: f"(({e}) or vector(0))"
LAP, SRV = "/d/cabi-laptops", "/d/cabi-servers111"
blue = [{"color":"blue","value":None}]
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":y0,"w":24,"h":2},"options":{"mode":"markdown","content":
  "### Estate health - laptops and servers\nFrom the hourly Laptop and Server Estate collectors (AD, PDQ, Xensam, Trend, FortiClient, Heimdal, vCenter, windows_exporter, WhatsUp Gold, Freshservice). "
  "[Laptop Estate](/d/cabi-laptops) · [Server Estate](/d/cabi-servers111) · [Cyber Essentials](/d/cabi-cyber-essentials)"}})
y = y0 + 2
for i,(nm,e,st,ds,lk,u,nv) in enumerate((
  ("Servers in use", 'max(server_devices{status="Active"})', blue, "Servers seen by any tool in the last 14 days.", SRV, "short", "-"),
  ("Servers not monitored", z('max(server_required_agent{agent="Monitoring",state="missing"})'), amb, "Servers in use with no windows_exporter and no WhatsUp Gold monitoring - an outage would go unnoticed.", SRV, "short", "0"),
  ("Server monitoring down", z('max(server_required_agent{agent="Monitoring",state="silent"})'), red, "windows_exporter not answering or WhatsUp Gold says down.", SRV, "short", "0"),
  ("Servers powered off", z('max(server_devices{status="Powered off"})'), [{"color":"green","value":None},{"color":"purple","value":1}], "VMs the hypervisor says are off - decommission or document.", SRV, "short", "0"),
  ("Server updates missing", z('max(server_missing_updates_total)'), [{"color":"green","value":None},{"color":"orange","value":1},{"color":"red","value":50}], "Critical/important updates not installed across all servers (Heimdal / Windows Update).", SRV, "short", "0"),
  ("Server P1 actions", z('max(server_by_priority{priority="P1"})'), red, "Servers with a P1 item on the Server Estate worklist.", SRV, "short", "0"))):
    etile(nm, e, i*4, y, 4, st, ds, lk, u, nv)
y += 4
for i,(nm,e,st,ds,lk,u,nv) in enumerate((
  ("Laptops in use", 'sum(laptop_devices{class="laptop",status="Active"})', blue, "Laptops seen by any tool in the last 30 days.", LAP, "short", "-"),
  ("Laptops not seen 90d+", z('sum(laptop_devices{class="laptop",status="Dormant"})'), amb, "Locate or retire.", LAP, "short", "0"),
  ("Laptops past replacement age", z('max(laptop_active_replace_overdue)'), amb, "Laptops in use older than the replacement policy.", LAP, "short", "0"),
  ("Laptop P1 actions", z('max(laptop_helpdesk_laptops_by_priority{priority="P1"})'), red, "Laptops with a P1 item on the helpdesk worklist.", LAP, "short", "0"),
  ("Laptop collector", 'time() - max(laptop_collector_last_run_timestamp)', [{"color":"green","value":None},{"color":"orange","value":7200},{"color":"red","value":21600}], "Time since the Laptop Estate collector last ran (hourly).", LAP, "dtdurations", "never"),
  ("Server collector", 'time() - max(server_collector_last_run_timestamp)', [{"color":"green","value":None},{"color":"orange","value":7200},{"color":"red","value":21600}], "Time since the Server Estate collector last ran (hourly).", SRV, "dtdurations", "never"))):
    etile(nm, e, i*4, y, 4, st, ds, lk, u, nv)
y += 4
for x, title, metric in ((0, "Server worklist - actions to do", "server_helpdesk_action"), (12, "Laptop worklist - actions to do", "laptop_helpdesk_action")):
    P.append({"id":nid(),"type":"bargauge","title":title,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":12,"h":9},
      "description":"Each action and how many devices need it (P1 first). Open the estate dashboard for the device list.",
      "targets":[{"refId":"A","datasource":PROM,"expr":f'sort_desc({metric}{{priority=~"P1|P2"}})',"instant":True,"legendFormat":"{{priority}}  {{action}}"}],
      "fieldConfig":{"defaults":{"decimals":0,"min":0,"color":{"mode":"fixed","fixedColor":"orange"},
         "links":[{"title":"Open","url":SRV if x == 0 else LAP}]},"overrides":[{"matcher":{"id":"byRegexp","options":"^P1.*"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"red"}}]}]},
      "options":{"orientation":"horizontal","displayMode":"basic","showUnfilled":True,"valueMode":"color","namePlacement":"left","sizing":"manual","minVizHeight":16,"maxVizHeight":22,
         "text":{"titleSize":12,"valueSize":13},"reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
# ---- Automation (Invoke-ServerFixes.ps1 on HQ-AUTO1, Pushgateway job server_autofix) - added 22 Nov 2026
y += 9
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":y,"w":24,"h":2},"options":{"mode":"markdown","content":
  "### Automation - server fixes\nWeekday pipeline on HQ-AUTO1: deploys windows_exporter to unmonitored Windows servers and launches a Nessus catch-up scan for servers not scanned in 30 days. "
  "Counts are from the last run; the full report is the pipeline artifact (D:\\ScriptOutput\\server-fixes)."}})
y += 2
AF = lambda f, r: f'max(server_autofix_servers{{fix="{f}",result="{r}"}})'
for i,(nm,e,st,ds,u,nv) in enumerate((
  ("Monitoring deployed", AF("Monitoring","ok"), [{"color":"green","value":None}], "Servers that got windows_exporter on the last run.", "short", "-"),
  ("Monitoring failed", AF("Monitoring","failed"), red, "Deploy failed (WinRM / permissions) - see the pipeline report.", "short", "-"),
  ("Nessus scans launched", AF("Nessus","ok"), [{"color":"green","value":None}], "Servers added to the Nessus catch-up scan on the last run.", "short", "-"),
  ("Needs a person", f'sum(server_autofix_servers{{result=~"failed|manual"}})', amb, "Fixes that failed or need a manual step - see the pipeline report.", "short", "-"),
  ("Queued for next run", f'sum(server_autofix_servers{{result="queued"}})', [{"color":"blue","value":None}], "Over the per-run limit - picked up next run.", "short", "-"),
  ("Last auto-fix run", 'time() - max(server_autofix_last_run_timestamp)', [{"color":"green","value":None},{"color":"orange","value":129600},{"color":"red","value":302400}], "Time since the server-fixes pipeline last ran with -Apply (weekdays).", "dtdurations", "never"))):
    etile(nm, e, i*4, y, 4, st, ds, SRV, u, nv)

# ---- AWS Juno GPU server on/off (added Dec 2026; data from the AWS collector every 15 minutes)
JUNO = 'aws_ec2_instance_running{job="aws",name=~"(?i).*juno.*"}'
y = max(p["gridPos"]["y"] + p["gridPos"]["h"] for p in P)
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":y,"w":24,"h":2},"options":{"mode":"markdown","content":
  "### AWS - Juno GPU server\nOn/off from the AWS collector (every 15 minutes, so times are to within about 15 minutes). The GPU server costs money while it is on."}})
y += 2
ONOFF=[{"type":"value","options":{"1":{"text":"ON","color":"blue","index":0},"0":{"text":"OFF","color":"#5a5f6a","index":1}}}]
p = stat("", f'max by (name) ({JUNO})', 0, y, 6, 4, [{"color":"#5a5f6a","value":None},{"color":"blue","value":1}], mappings=ONOFF,
         desc="Is the Juno GPU server running right now?", size=(14,30))
p["targets"][0]["legendFormat"] = "{{name}}"; p["options"]["textMode"] = "value_and_name"; p["fieldConfig"]["defaults"]["noValue"] = "no data"
p = stat("Turned on", 'max(aws_ec2_running_since_timestamp{job="aws",name=~"(?i).*juno.*"}) * 1000', 6, y, 4, 4, [{"color":"blue","value":None}],
         unit="dateTimeFromNow", desc="When it was last started. Blank while it is off.", size=(14,22))
p["fieldConfig"]["defaults"]["noValue"] = "(off)"
p = stat("Turned off", f'(max(max_over_time((timestamp({JUNO} == 1))[7d:5m])) * 1000) and on () (max({JUNO}) == 0)', 10, y, 4, 4,
         [{"color":"#5a5f6a","value":None}], unit="dateTimeFromNow", desc="Last time it was seen running before it was stopped (to within ~15 minutes). Blank while it is on.", size=(14,22))
p["fieldConfig"]["defaults"]["noValue"] = "-"
p = stat("Hours on - last 24h", f'avg_over_time((max({JUNO}))[24h:5m]) * 24', 14, y, 5, 4, [{"color":"blue","value":None}], unit="h",
         desc="How long it was running in the last 24 hours.", size=(14,30))
p["fieldConfig"]["defaults"]["decimals"] = 1
stat("Switched on/off - 24h", f'sum(changes((max({JUNO}))[24h:5m])) or vector(0)', 19, y, 5, 4, [{"color":"#5a5f6a","value":None}],
     desc="How many times it was turned on or off in the last 24 hours.", size=(14,30))
y += 4
P.append({"id":nid(),"type":"state-timeline","title":"Juno GPU server - on/off, last 7 days","datasource":PROM,"timeFrom":"7d",
  "gridPos":{"x":0,"y":y,"w":24,"h":4},"description":"Blue = on, grey = off. Hover for the exact times.",
  "targets":[{"refId":"A","datasource":PROM,"expr":f'max by (name) ({JUNO})',"legendFormat":"{{name}}","interval":"5m"}],
  "fieldConfig":{"defaults":{"mappings":ONOFF,"color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"#5a5f6a","value":None},{"color":"blue","value":1}]},
     "custom":{"fillOpacity":80,"lineWidth":0}},"overrides":[]},
  "options":{"showValue":"never","mergeValues":True,"rowHeight":0.8,"legend":{"showLegend":False},"tooltip":{"mode":"single"}}})

# ---- MarkLogic servers: patching and reboots (added Dec 2026; node_exporter job="linux" + cabi-linux-updates textfile, checked every 6 hours)
ML_SET = 'max by (instance) (node_systemd_unit_state{job="linux",name="MarkLogic.service"})'
ml = lambda m: f'({m}{{job="linux"}} and on (instance) {ML_SET})'
ml_srv = lambda e: f'label_replace({e}, "server", "$1", "instance", "([^:.]+).*")'
ML_SECQ = f'sum by (instance) (cabi_linux_update_advisories{{job="linux",type="security",severity=~"critical|important"}} and on (instance) {ML_SET})'
ML_AGE = f'(time() - {ml("cabi_linux_security_update_oldest_issued_timestamp")}) / 86400'
ml_y = max(p["gridPos"]["y"] + p["gridPos"]["h"] for p in P)
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":ml_y,"w":24,"h":2},"options":{"mode":"markdown","content":
  "### MarkLogic servers - patching and reboots\nFrom each RHEL MarkLogic server (node_exporter + the read-only dnf/yum check every 6 hours). **Cyber Essentials**: critical/important security updates must be installed within **14 days** of release. "
  "Reboot one MarkLogic host at a time. [Linux Servers](/d/cabi-linux)"}})
ml_y += 2
def ml_tile(name, expr, x, steps, desc, unit="short", dec=0, nov="0"):
    P.append({"id":nid(),"type":"stat","title":"","description":desc,"datasource":PROM,"gridPos":{"x":x,"y":ml_y,"w":3,"h":4},
      "targets":[{"refId":"A","datasource":PROM,"expr":expr,"instant":True,"legendFormat":name}],
      "fieldConfig":{"defaults":{"unit":unit,"decimals":dec,"noValue":nov,"color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":c,"value":v} for v,c in steps]},
         "links":[{"title":"Open Linux Servers","url":"/d/cabi-linux","oneClick":True}]},"overrides":[]},
      "options":{"colorMode":"background","graphMode":"none","textMode":"value_and_name","justifyMode":"center","text":{"titleSize":14,"valueSize":30},
        "reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
ML_G, ML_A, ML_R = "green", "orange", "red"
ml_tile("ML servers reporting", f'count({ml("up")} == 1) or vector(0)', 0, [(None,"blue")], "MarkLogic servers whose node_exporter is answering.", nov="-")
ml_tile("ML security updates (crit/imp)", f'sum({ML_SECQ}) or vector(0)', 3, [(None,ML_G),(1,ML_A),(20,ML_R)], "Critical + Important Red Hat security advisories not yet installed, all MarkLogic servers.")
ml_tile("ML oldest security update", f'max({ML_AGE}) or vector(0)', 6, [(None,ML_G),(7,ML_A),(14,ML_R)], "Age of the oldest critical/important security advisory still not installed. Over 14 days = Cyber Essentials fail.", unit="d")
ml_tile("ML servers over 14 days", f'count({ML_AGE} > 14) or vector(0)', 9, [(None,ML_G),(1,ML_R)], "MarkLogic servers with a critical/important security update outstanding for over 14 days.")
ml_tile("ML reboot needed", f'count({ml("cabi_linux_reboot_required")} == 1) or vector(0)', 12, [(None,ML_G),(1,ML_A)], "Updates installed (usually kernel / glibc) that only take effect after a reboot.")
ml_tile("ML longest uptime", f'max(time() - {ml("node_boot_time_seconds")}) / 86400', 15, [(None,ML_G),(60,ML_A),(120,ML_R)], "Days since the longest-running MarkLogic server last rebooted.", unit="d", nov="-")
ml_tile("ML longest since patched", f'max(time() - {ml("cabi_linux_last_package_install_timestamp")}) / 86400', 18, [(None,ML_G),(30,ML_A),(60,ML_R)], "Days since packages were last installed on the least recently patched MarkLogic server.", unit="d", nov="-")
ml_tile("ML update check failing", f'count({ml("cabi_linux_updates_check_ok")} == 0) or vector(0)', 21, [(None,ML_G),(1,ML_A)], "Servers whose dnf/yum could not reach the repositories (not registered / no route to Red Hat) - patch status unknown.")
ml_y += 4
ML_T = [ml_srv(f'max by (instance) ({ml("up")})'),
        ml_srv(f'{ML_SECQ} or (max by (instance) ({ml("up")}) * 0)'),
        ml_srv(f'max by (instance) ({ml("cabi_linux_updates_pending_packages")})'),
        ml_srv(f'max by (instance) ({ML_AGE})'),
        ml_srv(f'max by (instance) ({ml("cabi_linux_reboot_required")})'),
        ml_srv(f'max by (instance) (time() - {ml("node_boot_time_seconds")}) / 86400'),
        ml_srv(f'max by (instance) (time() - {ml("cabi_linux_last_package_install_timestamp")}) / 86400')]
ML_COLS = ["server","Value #A","Value #B","Value #C","Value #D","Value #E","Value #F","Value #G"]
ML_NAMES = {"server":"Server","Value #A":"Reporting","Value #B":"Security updates (crit/imp)","Value #C":"Packages pending","Value #D":"Oldest security update (days)",
            "Value #E":"Reboot needed","Value #F":"Up for (days)","Value #G":"Last patched (days ago)"}
def ml_ov(name, *props): return {"matcher":{"id":"byName","options":name},"properties":list(props)}
ML_TH = lambda *s: {"id":"thresholds","value":{"mode":"absolute","steps":[{"color":c,"value":v} for v,c in s]}}
ML_BG = {"id":"custom.cellOptions","value":{"type":"color-background","mode":"basic"}}
P.append({"id":nid(),"type":"table","title":"MarkLogic servers - patching and reboots","datasource":PROM,"gridPos":{"x":0,"y":ml_y,"w":24,"h":8},
  "description":"One row per MarkLogic server. Red = Cyber Essentials risk (security update outstanding over 14 days) or not reporting. Click a server for the Linux Servers dashboard.",
  "targets":[{"refId":chr(65+i),"datasource":PROM,"expr":e,"instant":True,"format":"table"} for i,e in enumerate(ML_T)],
  "transformations":[{"id":"merge","options":{}},{"id":"organize","options":{"excludeByName":{"Time":True,"instance":True},
     "indexByName":{k:i for i,k in enumerate(ML_COLS)},"renameByName":ML_NAMES}},{"id":"filterFieldsByName","options":{"include":{"names":ML_COLS}}}],
  "options":{"showHeader":True,"cellHeight":"sm","sortBy":[{"displayName":"Oldest security update (days)","desc":True}],"footer":{"show":False}},
  "fieldConfig":{"defaults":{"custom":{"align":"left","filterable":True},"noValue":"-","decimals":0},"overrides":[
     ml_ov("Server",{"id":"links","value":[{"title":"Linux Servers","url":"/d/cabi-linux"}]},{"id":"custom.width","value":150}),
     ml_ov("Reporting",{"id":"mappings","value":[{"type":"value","options":{"1":{"text":"yes","color":"green","index":0},"0":{"text":"NO","color":"red","index":1}}}]},ML_BG,{"id":"custom.width","value":90}),
     ml_ov("Security updates (crit/imp)",ML_TH((None,"green"),(1,"orange"),(20,"red")),{"id":"color","value":{"mode":"thresholds"}},ML_BG),
     ml_ov("Oldest security update (days)",ML_TH((None,"green"),(7,"orange"),(14,"red")),{"id":"color","value":{"mode":"thresholds"}},ML_BG),
     ml_ov("Reboot needed",{"id":"mappings","value":[{"type":"value","options":{"1":{"text":"YES","color":"orange","index":0},"0":{"text":"no","color":"green","index":1}}}]},ML_BG,{"id":"custom.width","value":110}),
     ml_ov("Up for (days)",ML_TH((None,"green"),(60,"orange"),(120,"red")),{"id":"color","value":{"mode":"thresholds"}},{"id":"custom.cellOptions","value":{"type":"color-text"}}),
     ml_ov("Last patched (days ago)",ML_TH((None,"green"),(30,"orange"),(60,"red")),{"id":"color","value":{"mode":"thresholds"}},{"id":"custom.cellOptions","value":{"type":"color-text"}})]}})

# ---- shared helpers for the "at a glance" blocks (added Dec 2026)
def _g_tile(name, expr, x, y, w, steps, desc, link, unit="short", dec=0, nov="-", maps=None, h=4):
    P.append({"id":nid(),"type":"stat","title":"","description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":h},
      "targets":[{"refId":"A","datasource":PROM,"expr":expr,"instant":True,"legendFormat":name}],
      "fieldConfig":{"defaults":{"unit":unit,"decimals":dec,"noValue":nov,"mappings":maps or [],"color":{"mode":"thresholds"},
         "thresholds":{"mode":"absolute","steps":[{"color":c,"value":v} for v,c in steps]},
         **({"links":[{"title":"Open","url":link,"oneClick":True}]} if link else {})},"overrides":[]},
      "options":{"colorMode":"background","graphMode":"none","textMode":"value_and_name","justifyMode":"center","text":{"titleSize":13,"valueSize":26},
        "reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
def _g_hdr(text, y):
    P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":y,"w":24,"h":2},"options":{"mode":"markdown","content":text}})
def _g_rows(sections, y):
    """sections: [(header_markdown, [(name, expr, steps, desc, link, unit, dec, nov[, maps]) ...]), ...] - 8 tiles per row (w=3)"""
    for hdr, tiles in sections:
        _g_hdr(hdr, y); y += 2
        for i, t in enumerate(tiles):
            t = tuple(t) + ("short", 0, "0", None)[len(t) - 5:] if len(t) < 9 else tuple(t)
            name, expr, steps, desc, link, unit, dec, nov, maps = t[:9]
            _g_tile(name, expr, (i % 8) * 3, y + (i // 8) * 4, 3, steps, desc, link, unit, dec, nov, maps)
        y += ((len(tiles) + 7) // 8) * 4
    return y
def _g_insert_before(anchor, build):
    """Insert the panels made by build(y) at the y of the text panel whose content contains `anchor`; push everything below down."""
    ay = next(p["gridPos"]["y"] for p in P if p.get("type") == "text" and anchor in p.get("options", {}).get("content", ""))
    start = len(P); end_y = build(ay); added = P[start:]
    h = max(p["gridPos"]["y"] + p["gridPos"]["h"] for p in added) - ay
    for p in P[:start]:
        if p["gridPos"]["y"] >= ay: p["gridPos"]["y"] += h
OK_, AM_, RD_, BL_, GR_ = "green", "orange", "red", "blue", "#5a5f6a"
LO = lambda a, b: [(None, OK_), (a, AM_), (b, RD_)]          # more is worse
HI = lambda a, b: [(None, RD_), (a, AM_), (b, OK_)]          # less is worse
INFO_ = [(None, BL_)]
z_ = lambda e: f"(({e}) or vector(0))"

# ---- NOC at a glance: backups, connectivity, capacity, changes, directory, helpdesk, coming up (added Dec 2026)
FGJ = 'job="fortigate"'
def _noc_glance(y):
    return _g_rows([
     ("### Backups - last night\nVeeam, AKS (Azure Backup) and AWS snapshots. [Backups](/d/cabi-backups) · [Backup Map](/d/cabi-backup-map)", [
      ("Veeam jobs failed", z_('count(max by (server, job_name) (veeam_job_last_result) == 2)'), LO(1,1), "Veeam jobs whose last run failed.", "/d/cabi-backups"),
      ("Veeam jobs warning", z_('count(max by (server, job_name) (veeam_job_last_result) == 1)'), LO(1,5), "Veeam jobs whose last run finished with a warning.", "/d/cabi-backups"),
      ("VMs - last backup failed", z_('max(veeam_vm_latest_state{result="failed"})'), LO(1,1), "VMs whose most recent backup failed.", "/d/cabi-backups"),
      ("Longest since good Veeam backup", 'max(time() - max by (server, job_name) (veeam_job_last_success_timestamp{type=~"Backup|EndpointBackup"})) / 3600', LO(26,48), "Hours since the backup job that has gone longest without a Success/Warning result.", "/d/cabi-backups", "h", 0, "-"),
      ("Immutable copy age", 'min(time() - veeam_job_last_success_timestamp{job_name=~"(?i).*immutable.*"}) / 3600', LO(26,48), "Hours since the immutable (ransomware-proof) Veeam copy last succeeded.", "/d/cabi-backups", "h", 0, "-"),
      ("AKS backups failed 24h", z_('sum(aks_backup_jobs_24h{result="failed"})'), LO(1,1), "Azure Backup jobs for AKS that failed in the last 24 hours.", "/d/cabi-backups"),
      ("Oldest AWS snapshot", 'max((time() - max by (region, volume_id) (aws_ebs_snapshot_latest_timestamp{job="aws"})) / 3600 and on (region, volume_id) max by (region, volume_id) (aws_ebs_volume_info{job="aws",backup_tag!=""}))', LO(26,50), "Hours since the oldest 'latest snapshot' of an AWS volume tagged for backup.", "/d/cabi-backups", "h", 0, "-"),
      ("Veeam repo fullest", 'max(100 * (1 - veeam_repo_free_bytes / veeam_repo_capacity_bytes))', LO(85,95), "Used % of the fullest Veeam repository.", "/d/cabi-backups", "percent", 0, "-")]),
     ("### Connectivity\nInternet circuits, site and cloud VPNs, switches and Wi-Fi. [Network Map](/d/cabi-network-map) · [iOmart Map](/d/cabi-iomart-map) · [AKS Network Map](/d/cabi-aks-network-map)", [
      ("HQ internet circuits up", f'sum(max by (switch) (fortigate_switch_port_up{{{FGJ},switch=~"H-426E|G-426E",port="port16"}}))', HI(1,2), "Oxford (BT) and Winnersh (Vodafone) Virgin circuits - 2 = both up.", "/d/cabi-network-map", "short", 0, "-"),
      ("HQ gateways not pinging", z_('count(probe_success{job="circuit-ping"} == 0)'), LO(1,2), "HSRP gateway VIPs (.193 / .225) not answering ping.", "/d/cabi-network-map"),
      ("Silwood internet", f'min(fortigate_interface_up{{{FGJ},site="Silwood",interface="port13"}})', [(None,RD_),(1,OK_)], "Silwood internet link (port13).", "/d/cabi-network-map", "short", 0, "-", [{"type":"value","options":{"1":{"text":"UP","index":0},"0":{"text":"DOWN","index":1}}}]),
      ("FortiGate VPNs down", z_(f'count(fortigate_ipsec_tunnel_up{{{FGJ}}} == 0)'), LO(1,2), "Site-to-site tunnels down on the FortiGates (Silwood, Azure, iOmart).", "/d/cabi-network-hq"),
      ("Azure VPNs down", z_('count(aksnet_vpn_connected{job="aks-network"} == 0)'), LO(1,2), "Azure VPN connections not connected (Azure side).", "/d/cabi-aks-network-map"),
      ("iOmart tunnels down", z_('count(vcd_ipsec_tunnel_up{job="vcd"} == 0 and on (edge, tunnel) vcd_ipsec_enabled{job="vcd"} == 1)'), LO(1,2), "IPsec tunnels down as iOmart sees them.", "/d/cabi-iomart-map"),
      ("FortiSwitches offline", z_(f'count(fortigate_switch_up{{{FGJ}}} == 0)'), LO(1,1), "FortiLink switches not connected.", "/d/cabi-network-map"),
      ("FortiAPs not connected", z_(f'count(fortigate_ap_up{{{FGJ},ap=~"AP-.*"}} == 0)'), LO(1,3), "Our access points (AP-*) not connected.", "/d/cabi-network-map")]),
     ("### Capacity headroom\nThings that fill slowly and only alert when it is nearly too late. [VMware](/d/cabi-vmware) · [iOmart](/d/cabi-iomart-vcd) · [AKS Network Map](/d/cabi-aks-network-map)", [
      ("Fullest datastore", 'max(100 * (1 - max by (ds_name) (vmware_datastore_freespace_size) / max by (ds_name) (vmware_datastore_capacity_size)))', LO(75,85), "Used % of the fullest vSphere datastore.", "/d/cabi-vmware", "percent", 0, "-"),
      ("ME5 pool used", 'max(cabi:me5_pool_used:percent)', LO(75,85), "Dell ME5 pool used %.", "/d/cabi-vmware", "percent", 0, "-"),
      ("Compellent used", '100 * (1 - sum(max by (ds_name) (vmware_datastore_freespace_size{ds_name=~"HQ-SC-.*"})) / sum(max by (ds_name) (vmware_datastore_capacity_size{ds_name=~"HQ-SC-.*"})))', LO(75,85), "Dell Compellent SCv3020 datastores, used % overall.", "/d/cabi-vmware", "percent", 0, "-"),
      ("iOmart storage used", 'max(100 * vcd_storage_policy_used_mb{job="vcd"} / (vcd_storage_policy_limit_mb{job="vcd"} > 0))', LO(75,85), "iOmart storage policy used % of quota.", "/d/cabi-iomart-vcd", "percent", 0, "-"),
      ("AKS subnet IPs used", 'max(100 * aksnet_subnet_ips_used{job="aks-network"} / (aksnet_subnet_ips_total{job="aks-network"} > 0))', LO(70,85), "Fullest AKS VNet subnet (IP addresses).", "/d/cabi-aks-network-map", "percent", 0, "-"),
      ("Linux fullest disk", '100 - min(cabi:linux_disk_free:percent)', LO(80,90), "Used % of the fullest filesystem on the Linux / MarkLogic servers.", "/d/cabi-linux", "percent", 0, "-"),
      ("Datastores over 85%", z_('count(100 * (1 - max by (ds_name) (vmware_datastore_freespace_size) / max by (ds_name) (vmware_datastore_capacity_size)) > 85)'), LO(1,3), "vSphere datastores over 85% used.", "/d/cabi-vmware"),
      ("Old VM snapshots (7d+)", z_('count((time() - vmware_vm_snapshot_timestamp_seconds) > 604800)'), LO(1,5), "VM snapshots older than 7 days - they grow until deleted.", "/d/cabi-vmware")]),
     ("### Changes, directory and helpdesk - last 24 hours\nMost incidents follow a change. [Kubernetes Changes](/d/cabi-aks-changes) · [Active Directory](/d/ad-domain-controllers) · [Freshservice](/d/cabi-freshservice)", [
      ("AKS changes 24h", z_('count(aks_k8s_change > time() - 86400)'), INFO_, "Kubernetes objects changed on AKS in the last 24 hours (audit log).", "/d/cabi-aks-changes"),
      ("Azure changes 24h", z_('count(aks_azure_change > time() - 86400)'), INFO_, "Changes to the AKS cluster and its Azure resources in the last 24 hours.", "/d/cabi-aks-changes"),
      ("iOmart tasks failed 24h", z_('max(vcd_tasks_failed_24h{job="vcd"})'), LO(1,5), "Cloud Director tasks that failed at iOmart.", "/d/cabi-iomart-vcd"),
      ("Juno switched on/off 24h", z_('sum(changes((max(aws_ec2_instance_running{job="aws",name=~"(?i).*juno.*"}))[24h:5m]))'), INFO_, "Times the AWS Juno GPU server was turned on or off.", None),
      ("AD replication failing", z_('count(max by (instance) (addc_replication_consecutive_failures{job="windows"}) > 0)'), LO(1,1), "Domain controllers with failing replication links.", "/d/ad-domain-controllers"),
      ("AD DCs not reporting", z_('count(time() - max by (instance) (addc_collector_last_run_timestamp_seconds{job="windows"}) > 3600)'), LO(1,1), "DCs whose AD collector has not reported for an hour.", "/d/ad-domain-controllers"),
      ("Urgent / high tickets", z_('count(freshservice_open_ticket{workspace="4",priority=~"Urgent|High"})'), LO(5,15), "Open Urgent and High priority IT tickets.", "/d/cabi-freshservice"),
      ("Tickets past due", z_('sum(freshservice_open_ticket_overdue{workspace="4"})'), LO(10,25), "Open IT tickets past their due time.", "/d/cabi-freshservice")]),
     ("### Coming up\nExpiries and planned work. [Kubernetes Health](/d/cabi-k8s-health) · [AKS Health](/d/cabi-aks-health) · [EOL catalogue](/d/cabi-software-eol)", [
      ("Certificates expiring 30d", z_('count(((certmanager_certificate_expiration_timestamp_seconds - time()) / 86400 < 30) > -7)') + " + " + z_('count(((min by (instance) (probe_ssl_earliest_cert_expiry{job=~".*blackbox.*"}) - time()) / 86400 < 30) > -7)'), LO(1,3), "cert-manager certificates and website certificates expiring within 30 days.", "/d/cabi-k8s-health"),
      ("On-prem K8s support left", 'min(cabi_health_k8s_support_days_left)', HI(30,90), "Days until the on-prem Kubernetes version goes out of support.", "/d/cabi-k8s-health", "d", 0, "-"),
      ("AKS node image age", '(time() - min(cabi_aks_nodepool_image_date)) / 86400', LO(35,60), "Days since the oldest AKS node image was released (new ones ~weekly).", "/d/cabi-aks-health", "d", 0, "-"),
      ("ML reboots due", z_('count((cabi_linux_reboot_required{job="linux"} and on (instance) max by (instance) (node_systemd_unit_state{job="linux",name="MarkLogic.service"})) == 1)'), LO(1,3), "MarkLogic servers needing a reboot after updates.", "/d/cabi-linux"),
      ("Windows reboots due", z_('count(max by (instance) (cabi_reboot_pending_any{job="windows"}) == 1)'), LO(1,10), "Windows servers with a reboot pending.", "/d/cabi-windows"),
      ("Servers unsupported OS", z_('max(server_os_compliance{state="Unsupported OS"})'), LO(1,3), "Servers on an operating system past end of support.", "/d/cabi-servers111")])], y)
_g_insert_before("### Estate health - laptops and servers", _noc_glance)

d={"title":"NOC - live alerts","uid":"cabi-noc","tags":["noc","alerts","cabi"],"timezone":"browser","editable":True,"schemaVersion":39,"version":1,
   "refresh":"30s","time":{"from":"now-24h","to":"now"},"graphTooltip":0,"style":"dark",
   "links":[{"title":"Service Health Overview","type":"link","url":"/d/cabi-overview","icon":"dashboard"},{"title":"Alerts","type":"link","url":"/d/cabi-alerts","icon":"bolt"}],
   "templating":{"list":[]},"annotations":{"list":[]},"panels":P}
ack=[x for x in P if x.get("title")=="Acknowledged"][0]
ack["options"]["reduceOptions"]={"calcs":["count"],"fields":"/.*/","values":False}
json.dump(d,open('noc-dashboard.json','w'),indent=2,ensure_ascii=False)
print(len(P),'panels; rule expr length',len(expr))

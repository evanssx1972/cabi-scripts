import json
PROM={"type":"prometheus","uid":"PBFA97CFB590B2093"}
AM={"type":"yesoreyeram-infinity-datasource","uid":"cabi-alertmanager-infinity"}
AMURL="http://prom-stack-kube-prometheus-alertmanager.monitoring.svc:9093/api/v2/alerts?active=true&silenced=true&inhibited=true&unprocessed=false"
P=[]; n=[0]
def nid(): n[0]+=1; return n[0]
def stat(title,expr,x,y,w,h,steps,desc,link=None,unit="none",dec=0,size=(14,40),graph="none"):
    P.append({"id":nid(),"type":"stat","title":title,"description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":h},
      "targets":[{"refId":"A","datasource":PROM,"expr":expr,"instant":graph=="none"}],
      "fieldConfig":{"defaults":{"unit":unit,"decimals":dec,"noValue":"-","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":steps},
        **({"links":[{"title":f"Open {title}","url":link,"oneClick":True}]} if link else {})},"overrides":[]},
      "options":{"colorMode":"background","graphMode":graph,"textMode":"value","justifyMode":"center","text":{"titleSize":size[0],"valueSize":size[1]},
        "reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
def table(title,exprs,x,y,w,h,desc,keep,rename,sort=None,link=None,ageunit=True,extra=()):
    ov=[]
    if ageunit: ov.append({"matcher":{"id":"byName","options":"Age"},"properties":[{"id":"unit","value":"dtdurations"},{"id":"custom.width","value":110}]})
    if link: ov.append({"matcher":{"id":"byName","options":link[0]},"properties":[{"id":"links","value":[{"title":"Open","url":link[1],"targetBlank":True}]}]})
    ov+=list(extra)
    P.append({"id":nid(),"type":"table","title":title,"description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":h},
      "targets":[{"refId":chr(65+i),"datasource":PROM,"expr":e,"instant":True,"format":"table"} for i,e in enumerate(exprs)],
      "transformations":([{"id":"merge","options":{}}] if len(exprs)>1 else [])+[{"id":"organize","options":{
         "excludeByName":{k:True for k in ["Time","__name__","job","instance","exported_job","container","endpoint","namespace","pod","service"]},
         "renameByName":rename,"indexByName":{k:i for i,k in enumerate(keep)}}},
         {"id":"filterFieldsByName","options":{"include":{"names":keep}}}],
      "options":{"showHeader":True,"cellHeight":"sm","sortBy":sort or [],"footer":{"show":False}},
      "fieldConfig":{"defaults":{"custom":{"filterable":True,"align":"left"},"noValue":"Nothing to show"},"overrides":ov}})
SEV=[{"matcher":{"id":"byName","options":"Severity"},"properties":[{"id":"custom.width","value":95},{"id":"custom.cellOptions","value":{"type":"color-text"}},
     {"id":"mappings","value":[{"type":"value","options":{"critical":{"color":"red","index":0},"high":{"color":"red","index":1},"medium":{"color":"orange","index":2},"low":{"color":"yellow","index":3}}}]}]}]
red=[{"color":"green","value":None},{"color":"red","value":1}]
amb=[{"color":"green","value":None},{"color":"orange","value":1}]
amb_red=lambda a,b:[{"color":"green","value":None},{"color":"orange","value":a},{"color":"red","value":b}]
# ---- header
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":0,"w":6,"h":8},"options":{"mode":"markdown","content":
 "## CABI SOC\nSecurity view across **Microsoft Defender / Entra / Intune**, **Trend Vision One**, **FortiClient EMS**, **FortiAnalyzer** and **Nessus**.\n\n"
 "Top row = what needs a person now. Second row = posture. Tables below are the work queues - click a name to open it in the source console.\n\n"
 "[NOC](/d/cabi-noc) · [Microsoft](/d/cabi-ms-security) · [Trend](/d/cabi-tv1) · [FortiClient](/d/cabi-forticlient) · [FortiAnalyzer](/d/cabi-fortianalyzer) · [Nessus](/d/cabi-nessus) · [KEV](/d/cabi-kev)"}})
# ---- needs action now
stat("Security alerts firing",'count(cabi:noc_alerts{area="Security"}) or vector(0)',6,0,3,4,red,"CABI security alert rules firing now (details in the table below).")
stat("Defender incidents (high)",'sum(ms_incidents_open{severity=~"high|critical"}) or vector(0)',9,0,3,4,red,"Open Microsoft Defender XDR incidents of high or critical severity.",link="/d/cabi-ms-security")
stat("Trend alerts open (high+)",'sum(tv1_alerts_open{severity=~"high|critical"}) or vector(0)',12,0,3,4,red,"Open Trend Vision One Workbench alerts, high or critical.",link="/d/cabi-tv1")
stat("FAZ high/critical 24h",'sum(faz_alerts_24h{severity=~"high|critical"}) or vector(0)',15,0,3,4,amb_red(1,10),"FortiAnalyzer event-handler alerts of high/critical severity in the last 24 hours.",link="/d/cabi-fortianalyzer")
stat("Risky users",'max(ms_risky_users_total) or vector(0)',18,0,3,4,red,"Entra ID users at risk or confirmed compromised.",link="/d/cabi-ms-security")
stat("Malware detections 30d",'max(ems_detections_30d) or vector(0)',21,0,3,4,amb_red(1,5),"FortiClient antivirus / anti-ransomware detections in the last 30 days.",link="/d/cabi-forticlient")
# ---- posture
stat("Secure Score",'max(ms_secure_score_percent)',6,4,3,4,[{"color":"red","value":None},{"color":"orange","value":50},{"color":"green","value":70}],"Microsoft Secure Score as % of maximum. Target 70%+.",unit="percent",graph="area",link="/d/cabi-ms-security")
stat("Exposure score",'max(ms_mde_exposure_score)',9,4,2,4,amb_red(30,70),"Defender for Endpoint exposure score (lower is better): green <30, amber <70.",link="/d/cabi-ms-security")
stat("High-risk machines",'sum(ms_mde_machines_by_risk{risk="high"}) or vector(0)',11,4,2,4,red,"Machines Defender rates high risk.",link="/d/cabi-ms-security")
stat("Intune non-compliant",'sum(ms_intune_devices{compliance="noncompliant"}) or vector(0)',13,4,3,4,amb_red(1,20),"Intune-managed devices not compliant with policy.",link="/d/cabi-ms-security")
stat("EMS endpoints with problems",'max(ems_endpoints_with_problems) or vector(0)',16,4,3,4,amb_red(1,25),"FortiClient endpoints seen in 7 days with AV/RTP off, signatures or client out of date, quarantined or malware.",link="/d/cabi-forticlient")
stat("Trend endpoints with problems",'max(tv1_endpoints_with_problems) or vector(0)',19,4,3,4,amb_red(1,25),"Trend endpoints with sensor disconnected, protection off, out of date or isolated.",link="/d/cabi-tv1")
stat("EOL + exploited hosts",'count(count by (host) (nessus_finding{kev="1"}) and on (host) count by (host) (nessus_finding{eol="1"})) or vector(0)',22,4,2,4,red,"Nessus hosts with end-of-life software AND known-exploited vulnerabilities.",link="/d/cabi-nessus")
# ---- alerts queue (Alertmanager)
P.append({"id":nid(),"type":"table","title":"Security alerts firing","datasource":AM,"gridPos":{"x":0,"y":8,"w":24,"h":7},
  "description":"CABI security alert rules firing now, critical first. Acknowledged = silenced in Alertmanager.",
  "targets":[{"refId":"A","datasource":AM,"type":"json","source":"url","parser":"backend","format":"table","url":AMURL,"url_options":{"method":"GET","data":""},"root_selector":"",
    "columns":[{"selector":"labels.severity","text":"severity","type":"string"},{"selector":"labels.alertname","text":"alertname","type":"string"},
               {"selector":"annotations.summary","text":"summary","type":"string"},{"selector":"startsAt","text":"startsAt","type":"timestamp"},
               {"selector":"status.state","text":"state","type":"string"},{"selector":"labels.team","text":"team","type":"string"}],"filters":[],
    "filterExpression":"team == 'security' && severity != 'info'"}],
  "transformations":[{"id":"organize","options":{"excludeByName":{"team":True},"renameByName":{"severity":"Severity","alertname":"Alert","summary":"What's wrong","startsAt":"Firing since","state":"Status"}}}],
  "options":{"showHeader":True,"cellHeight":"sm","sortBy":[{"displayName":"Severity","desc":False}]},
  "fieldConfig":{"defaults":{"custom":{"align":"left"},"noValue":"No security alerts firing"},"overrides":[
     {"matcher":{"id":"byName","options":"Severity"},"properties":[{"id":"custom.width","value":110},{"id":"custom.cellOptions","value":{"type":"color-background","mode":"basic"}},
        {"id":"mappings","value":[{"type":"value","options":{"critical":{"text":"CRITICAL","color":"red","index":0},"warning":{"text":"WARNING","color":"orange","index":1}}}]}]},
     {"matcher":{"id":"byName","options":"Firing since"},"properties":[{"id":"unit","value":"dateTimeFromNow"},{"id":"custom.width","value":130}]},
     {"matcher":{"id":"byName","options":"Status"},"properties":[{"id":"custom.width","value":130},{"id":"custom.cellOptions","value":{"type":"color-text"}},
        {"id":"mappings","value":[{"type":"value","options":{"suppressed":{"text":"Acknowledged","color":"blue","index":0},"active":{"text":"Needs action","color":"red","index":1}}}]}]},
     {"matcher":{"id":"byName","options":"Alert"},"properties":[{"id":"custom.width","value":260}]}]}})
# ---- incident queues
table("Defender incidents (open)",['time() - ms_incident_open_created_timestamp'],0,15,8,10,
  "Open Microsoft Defender XDR incidents, newest first. Click the name to open it in the Defender portal.",
  ["severity","name","status","assigned","Value","url"],{"severity":"Severity","name":"Incident","status":"Status","assigned":"Assigned","Value":"Age"},
  sort=[{"displayName":"Age","desc":False}],link=("Incident","${__data.fields.url}"),extra=SEV+[{"matcher":{"id":"byName","options":"url"},"properties":[{"id":"custom.hidden","value":True}]}])
table("Trend Vision One workbench (open)",['time() - tv1_alert{status="Open"}'],8,15,8,10,
  "Open Trend Vision One Workbench alerts, newest first. Click the model to open the alert in Vision One.",
  ["severity","score","model","hosts","accounts","investigation","Value","link"],{"severity":"Severity","score":"Score","model":"Alert","hosts":"Hosts","accounts":"Accounts","investigation":"Investigation","Value":"Age"},
  sort=[{"displayName":"Age","desc":False}],link=("Alert","${__data.fields.link}"),extra=SEV+[{"matcher":{"id":"byName","options":"link"},"properties":[{"id":"custom.hidden","value":True}]},
     {"matcher":{"id":"byName","options":"Score"},"properties":[{"id":"custom.width","value":60}]}])
table("FortiAnalyzer high / critical (24h)",['time() - faz_alert_recent'],16,15,8,10,
  "FortiAnalyzer event-handler alerts of high or critical severity in the last 24 hours, newest first.",
  ["severity","subject","device","endpoint","user","open","Value"],{"severity":"Severity","subject":"Alert","device":"Device","endpoint":"Endpoint","user":"User","open":"Open","Value":"Age"},
  sort=[{"displayName":"Age","desc":False}],extra=SEV)
# ---- endpoints / identity
table("Malware detections (30 days)",['time() - ems_detection_timestamp'],0,25,12,9,
  "FortiClient antivirus / anti-ransomware detections, newest first: what was found, where, and what FortiClient did.",
  ["hostname","user","threat","file","action","Value"],{"hostname":"Endpoint","user":"User","threat":"Threat","file":"File","action":"Action","Value":"Age"},
  sort=[{"displayName":"Age","desc":False}])
table("High-risk machines (Defender)",['time() - ms_mde_machine_high_last_seen_timestamp'],12,25,6,9,
  "Machines Defender for Endpoint rates high risk or high exposure.",
  ["machine","os","risk","exposure","health","Value"],{"machine":"Machine","os":"OS","risk":"Risk","exposure":"Exposure","health":"Health","Value":"Last seen"},
  sort=[{"displayName":"Risk","desc":False}],ageunit=False,extra=[{"matcher":{"id":"byName","options":"Last seen"},"properties":[{"id":"unit","value":"dtdurations"}]}])
table("Risky users (Entra ID)",['time() - ms_risky_user_updated_timestamp'],18,25,6,9,
  "Users Entra ID Protection marks at risk or confirmed compromised. Reset password / revoke sessions, then dismiss in Entra.",
  ["user","level","state","Value"],{"user":"User","level":"Risk","state":"State","Value":"Updated"},
  sort=[{"displayName":"Risk","desc":False}],ageunit=False,extra=[{"matcher":{"id":"byName","options":"Updated"},"properties":[{"id":"unit","value":"dtdurations"}]},
     {"matcher":{"id":"byName","options":"Risk"},"properties":[{"id":"custom.cellOptions","value":{"type":"color-text"}},
        {"id":"mappings","value":[{"type":"value","options":{"high":{"color":"red","index":0},"medium":{"color":"orange","index":1},"low":{"color":"yellow","index":2}}}]}]}])
table("Endpoints with problems (FortiClient + Trend)",['time() - ems_endpoint_last_seen_timestamp{problems!="(none)"}','time() - tv1_endpoint_last_seen_timestamp{problems!="(none)"}'],0,34,12,9,
  "Endpoints whose protection needs fixing, from FortiClient EMS and Trend Vision One (seen recently, newest first).",
  ["hostname","user","problems","os","Value"],{"hostname":"Endpoint","user":"User","problems":"Problems","os":"OS","Value":"Last seen"},
  sort=[{"displayName":"Last seen","desc":False}],ageunit=False,extra=[{"matcher":{"id":"byName","options":"Last seen"},"properties":[{"id":"unit","value":"dtdurations"},{"id":"custom.width","value":110}]}])
table("Nessus priority: EOL hosts with exploited vulnerabilities",['nessus_finding{kev="1"} and on (host) (count by (host) (nessus_finding{eol="1"}) > 0)'],12,34,12,9,
  "Known-exploited findings on hosts that also run end-of-life software (from Nessus).",
  ["host","plugin","cves","ransomware","kev_added"],{"host":"Host","plugin":"Finding","cves":"CVEs","ransomware":"Ransomware","kev_added":"Added to KEV"},
  sort=[{"displayName":"Host","desc":False}],ageunit=False,extra=[{"matcher":{"id":"byName","options":"Ransomware"},"properties":[{"id":"mappings","value":[{"type":"value","options":{"1":{"text":"Yes","color":"red"},"0":{"text":""}}}]},{"id":"custom.cellOptions","value":{"type":"color-text"}}]}])
# ---- trend
P.append({"id":nid(),"type":"timeseries","title":"Security alert volume (new in last 24h)","datasource":PROM,"gridPos":{"x":0,"y":43,"w":16,"h":8},
  "description":"Rolling 24-hour count of new alerts by source. A sudden rise is worth a look even when no single alert is critical.",
  "targets":[{"refId":"A","datasource":PROM,"expr":'sum(ms_alerts_24h)',"legendFormat":"Microsoft Defender"},
             {"refId":"B","datasource":PROM,"expr":'sum(tv1_alerts_24h)',"legendFormat":"Trend Vision One"},
             {"refId":"C","datasource":PROM,"expr":'sum(faz_alerts_24h{severity=~"high|critical"})',"legendFormat":"FortiAnalyzer high/critical"},
             {"refId":"D","datasource":PROM,"expr":'max(tv1_oat_high_24h)',"legendFormat":"Trend high-risk techniques (OAT)"}],
  "fieldConfig":{"defaults":{"unit":"short","custom":{"fillOpacity":8,"lineWidth":2,"showPoints":"never"}},"overrides":[]},
  "options":{"legend":{"displayMode":"list","placement":"bottom"},"tooltip":{"mode":"multi"}}})
P.append({"id":nid(),"type":"table","title":"Security feeds","datasource":PROM,"gridPos":{"x":16,"y":43,"w":8,"h":8},
  "description":"Whether each security source is reporting. 'Down' = no data from that console - its numbers above are stale.",
  "targets":[{"refId":"A","datasource":PROM,"expr":'label_replace(max(ms_security_up), "feed","Microsoft","","") or label_replace(max(tv1_up), "feed","Trend Vision One","","") or label_replace(max(ems_up), "feed","FortiClient EMS","","") or label_replace(max(faz_up), "feed","FortiAnalyzer","","") or label_replace(max(nessus_up), "feed","Nessus","","")',"instant":True,"format":"table"},
             {"refId":"B","datasource":PROM,"expr":'label_replace(time() - max(ms_security_collector_last_run_timestamp), "feed","Microsoft","","") or label_replace(time() - max(tv1_collector_last_run_timestamp), "feed","Trend Vision One","","") or label_replace(time() - max(ems_collector_last_run_timestamp), "feed","FortiClient EMS","","") or label_replace(time() - max(faz_collector_last_run_timestamp), "feed","FortiAnalyzer","","") or label_replace(time() - max(nessus_collector_last_run_timestamp), "feed","Nessus","","")',"instant":True,"format":"table"}],
  "transformations":[{"id":"merge","options":{}},{"id":"organize","options":{"excludeByName":{"Time":True},"renameByName":{"feed":"Feed","Value #A":"Status","Value #B":"Last run"}}}],
  "options":{"showHeader":True,"cellHeight":"sm"},
  "fieldConfig":{"defaults":{"custom":{"align":"left"}},"overrides":[
     {"matcher":{"id":"byName","options":"Status"},"properties":[{"id":"custom.cellOptions","value":{"type":"color-background","mode":"basic"}},
        {"id":"mappings","value":[{"type":"value","options":{"1":{"text":"OK","color":"green"},"0":{"text":"Down","color":"red"}}}]}]},
     {"matcher":{"id":"byName","options":"Last run"},"properties":[{"id":"unit","value":"dtdurations"}]}]}})
# ---- layout: full-width header strip, then two rows of tiles with the name inside each tile (readable on a wall screen)
SHORT={"Security alerts firing":"Security alerts","Defender incidents (high)":"Defender incidents","Trend alerts open (high+)":"Trend alerts (high)",
 "FAZ high/critical 24h":"FAZ high/crit 24h","Risky users":"Risky users","Malware detections 30d":"Malware 30d","Secure Score":"Secure Score",
 "Exposure score":"Exposure score","High-risk machines":"High-risk machines","Intune non-compliant":"Intune non-compliant",
 "EMS endpoints with problems":"FortiClient problems","Trend endpoints with problems":"Trend problems","EOL + exploited hosts":"EOL + exploited"}
stats=[p for p in P if p["type"]=="stat"]
row1=[4,4,4,4,4,4]; row2=[4,3,3,4,4,3,3]
x=0
for i,p in enumerate(stats):
    w = row1[i] if i<6 else row2[i-6]
    if i==6: x=0
    p["gridPos"]={"x":x,"y":3 if i<6 else 7,"w":w,"h":4}; x+=w
    p["targets"][0]["legendFormat"]=SHORT.get(p["title"],p["title"]); p["title"]=""
    p["options"]["textMode"]="value_and_name"; p["options"]["text"]={"titleSize":16,"valueSize":34}
hdr=P[0]; hdr["gridPos"]={"x":0,"y":0,"w":24,"h":3}
hdr["options"]["content"]=("### CABI SOC - security operations\nMicrosoft Defender / Entra / Intune · Trend Vision One · FortiClient EMS · FortiAnalyzer · Nessus. "
 "Top row = needs a person now, second row = posture, tables = work queues (click a name to open it in the source console).  "
 "[NOC](/d/cabi-noc) · [Microsoft](/d/cabi-ms-security) · [Trend](/d/cabi-tv1) · [FortiClient](/d/cabi-forticlient) · [FortiAnalyzer](/d/cabi-fortianalyzer) · [Nessus](/d/cabi-nessus) · [KEV](/d/cabi-kev) · [Failed logins](/d/cabi-failed-logins)")
for p in P:
    if p["type"]!="stat" and p is not hdr: p["gridPos"]["y"]+=3
# ---- failed logins row (from the Failed logins dashboard), between posture tiles and the alert queue
for p in P:
    if p["gridPos"]["y"] >= 11: p["gridPos"]["y"] += 4
FL="/d/cabi-failed-logins"
LG='job="logins"'
def fltile(name, expr, x, steps, desc):
    P.append({"id":nid(),"type":"stat","title":"","description":desc,"datasource":PROM,"gridPos":{"x":x,"y":11,"w":4,"h":4},
      "targets":[{"refId":"A","datasource":PROM,"expr":expr,"instant":True,"legendFormat":name}],
      "fieldConfig":{"defaults":{"unit":"short","decimals":0,"noValue":"0","color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":steps},
         "mappings":[{"type":"value","options":{"-1":{"text":"Not connected","color":"text","index":0}}}],
         "links":[{"title":"Open Failed logins","url":FL,"oneClick":True}]},"overrides":[]},
      "options":{"colorMode":"background","graphMode":"none","textMode":"value_and_name","justifyMode":"center","text":{"titleSize":16,"valueSize":34},
        "reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
A3=lambda a,b:[{"color":"green","value":None},{"color":"orange","value":a},{"color":"red","value":b}]
ENT=f'(max(login_section_ok{{{LG},section="entra"}}) - 1)'
fltile("Failed sign-ins 24h", f'sum(login_failures_24h{{{LG},source="Entra ID",kind="failure"}}) or {ENT}', 0, A3(200,1000), "Failed Entra ID sign-ins in the last 24 hours (MFA prompts and other interrupts excluded).")
fltile("Password-spray IPs", f'count(login_ip_distinct_users_24h{{{LG},source="Entra ID"}} >= 10) or {ENT}', 4, [{"color":"green","value":None},{"color":"red","value":1}], "IPs that tried 10+ different Entra ID accounts in 24 hours.")
fltile("Locked / bad-IP blocks", f'sum(login_failures_24h{{{LG},source="Entra ID",category="Locked out / malicious IP blocked"}}) or {ENT}', 8, A3(1,50), "Entra ID sign-ins blocked: account locked out, or IP known for malicious activity.")
fltile("AD lockouts 24h", 'sum(increase(addc_auth_failures_total{job="ad-dc",type="lockout"}[24h]))', 12, A3(1,20), "Active Directory account lockouts (event 4740), all DCs.")
fltile("AD failed logons 24h", 'sum(increase(addc_auth_failures_total{job="ad-dc",type=~"logon|kerberos|ntlm"}[24h]))', 16, A3(2000,20000), "Failed Windows logons + Kerberos + NTLM failures on the domain controllers.")
fltile("Firewall admin fails 24h", f'sum(login_failures_24h{{{LG},source="FortiGate",category="Firewall admin login"}})', 20, A3(1,10), "Failed admin logins to the FortiGates (HQ and Silwood).")

# ---- Laptop / Server Estate + Cyber Essentials (added 21 Nov 2026)
y0 = max(p["gridPos"]["y"] + p["gridPos"]["h"] for p in P)
def etile(name, expr, x, y, w, steps, desc, link, unit="short", novalue="0"):
    P.append({"id":nid(),"type":"stat","title":"","description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":4},
      "targets":[{"refId":"A","datasource":PROM,"expr":expr,"instant":True,"legendFormat":name}],
      "fieldConfig":{"defaults":{"unit":unit,"decimals":0,"noValue":novalue,"color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":steps},
         "links":[{"title":"Open","url":link,"oneClick":True}]},"overrides":[]},
      "options":{"colorMode":"background","graphMode":"none","textMode":"value_and_name","justifyMode":"center","text":{"titleSize":15,"valueSize":32},
        "reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
z = lambda e: f"(({e}) or vector(0))"
LAP, SRV, CE = "/d/cabi-laptops", "/d/cabi-servers111", "/d/cabi-cyber-essentials"
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":y0,"w":24,"h":2},"options":{"mode":"markdown","content":
  "### Endpoint & server security posture\nEvery laptop needs **Trend XDR, PDQ, FortiClient**; every server **Trend, Heimdal, monitoring**; both a **supported OS patched within 14 days**. "
  "[Laptop Estate](/d/cabi-laptops) · [Server Estate](/d/cabi-servers111) · [Cyber Essentials Plus](/d/cabi-cyber-essentials)"}})
y = y0 + 2
pct = lambda a, b: f"100 * max({a}) / scalar(max({b}))"
for i,(nm,e,st,ds,lk,u) in enumerate((
  ("Laptops: no Trend", z('max(laptop_required_agent{agent="Trend",state="missing"})'), A3(1,10), "Laptops in use not in the Trend console.", LAP, "short"),
  ("Laptops: no FortiClient", z('max(laptop_required_agent{agent="FortiClient",state="missing"})'), A3(1,10), "Laptops in use not in FortiClient EMS.", LAP, "short"),
  ("Laptop agent compliance", '100 * max(laptop_required_all_ok) / scalar(sum(laptop_devices{class="laptop",status="Active"}))', [{"color":"red","value":None},{"color":"orange","value":90},{"color":"green","value":98}], "% of laptops in use with Trend, PDQ and FortiClient all checking in.", LAP, "percent"),
  ("Laptops: unsupported Windows", z('sum(laptop_os_compliance{state=~"Windows 10|Feature update out of support"})'), A3(1,20), "Windows 10 or an out-of-support Windows 11 feature update - no security updates.", LAP, "short"),
  ("Laptops: patches 2+ months", z('sum(laptop_os_compliance{state="Cumulative updates 2+ months behind"})'), A3(1,20), "Over the Cyber Essentials 14-day limit.", LAP, "short"),
  ("Servers: no Trend", z('max(server_required_agent{agent="Trend",state="missing"})'), A3(1,5), "Servers in use not in the Trend console.", SRV, "short"),
  ("Servers: no Heimdal", z('max(server_required_agent{agent="Heimdal",state="missing"})'), A3(1,5), "Servers in use without the Heimdal patching agent.", SRV, "short"),
  ("Servers: updates >14 days", z('max(server_os_compliance{state="Updates over 14 days"})'), A3(1,5), "Critical/important updates missing for over 14 days - Cyber Essentials automatic fail.", SRV, "short"))):
    etile(nm, e, i*3, y, 3, st, ds, lk, u)
y += 4
FW = z('count(fortigate_info{version=~"v?(5|6)\\\\..*|v?7\\\\.[02]\\\\..*"})') + " + " + z('count(fortigate_switch_end_of_support_timestamp < time())')
UPD = z('sum(laptop_os_compliance{state=~"Windows 10|Feature update out of support|Cumulative updates 2\\\\+ months behind"})') + " + " + z('count(count by (instance) (windows_update_pending_info{job="windows",severity=~"Critical|Important"}))')
for i,(nm,e,ds,u,nv,st) in enumerate((
  ("CE 1 Firewalls", FW, "FortiGates on unsupported FortiOS + switches past end of support.", "short", "0", red),
  ("CE 2 Secure config", z('count(nessus_host_eol_findings > 0)'), "Hosts with unsupported software (Nessus).", "short", "0", red),
  ("CE 3 Security updates", UPD, "Laptops unsupported / 2+ months behind + servers with critical/important updates pending.", "short", "0", red),
  ("CE 4 User access", z('max(laptop_issue_devices{issue=~"User.s AD account disabled.*"})') + " + " + z('max(ms_risky_users_total)'), "Leavers with laptops + risky users.", "short", "0", red),
  ("CE 5 Malware", z('sum(laptop_required_agent{agent=~"Trend|FortiClient",state="missing"})') + " + " + z('sum(ems_problem_endpoints{problem=~"AV off|Real-time protection off|AV signatures out of date"})'), "Laptops missing Trend/FortiClient + AV off or out of date.", "short", "0", red),
  ("CE MFA coverage", 'max(cabi_ce_mfa_coverage_percent)', "MFA on every cloud service - automatic fail if missing. Not collected yet.", "percent", "Not collected", [{"color":"red","value":None},{"color":"green","value":100}]),
  ("Servers: unsupported OS", z('max(server_os_compliance{state="Unsupported OS"})'), "Servers past vendor end of support.", "short", "0", red),
  ("Leavers with a laptop", z('max(laptop_issue_devices{issue=~"User.s AD account disabled.*"})'), "Laptops whose user's AD account is disabled - recover them.", "short", "0", A3(1,5)))):
    etile(nm, e, i*3, y, 3, st, ds, CE if nm.startswith("CE") else (SRV if nm.startswith("Servers") else LAP), u, nv)
y += 4
GAP = 'label_replace(time() - laptop_device_last_seen_timestamp{class="laptop",status="Active",agents_gap!=""}, "type", "Laptop", "", "") or label_replace(time() - server_device_last_seen_timestamp{status="Active",agents_gap!=""}, "type", "Server", "", "")'
table("Devices missing a security agent (laptops + servers)", [GAP], 0, y, 12, 9,
  "Every laptop / server in use missing a required agent (or with one silent). Fix list for the helpdesk / ops.",
  ["type","hostname","location","agents_gap","Value"], {"type":"Type","hostname":"Device","location":"Location","agents_gap":"Missing / silent","Value":"Last seen"},
  sort=[{"displayName":"Type","desc":False}], ageunit=False, extra=[{"matcher":{"id":"byName","options":"Last seen"},"properties":[{"id":"unit","value":"dtdurations"},{"id":"custom.width","value":100}]},
     {"matcher":{"id":"byName","options":"Missing / silent"},"properties":[{"id":"custom.cellOptions","value":{"type":"color-text"}},{"id":"color","value":{"mode":"fixed","fixedColor":"red"}}]}])
OSQ = ('label_replace(time() - laptop_device_last_seen_timestamp{class="laptop",status="Active",os_state=~"Windows 10|Feature update out of support|Cumulative updates 2\\\\+ months behind"}, "type", "Laptop", "", "") or '
       'label_replace(time() - server_device_last_seen_timestamp{status="Active",os_state=~"Unsupported OS|Updates over 14 days"}, "type", "Server", "", "")')
table("Unsupported or unpatched (laptops + servers)", [OSQ], 12, y, 12, 9,
  "Laptops on Windows 10 / out-of-support feature updates / 2+ months behind, and servers on an unsupported OS or with updates over 14 days - all Cyber Essentials fails.",
  ["type","hostname","location","os_state","Value"], {"type":"Type","hostname":"Device","location":"Location","os_state":"Problem","Value":"Last seen"},
  sort=[{"displayName":"Problem","desc":False}], ageunit=False, extra=[{"matcher":{"id":"byName","options":"Last seen"},"properties":[{"id":"unit","value":"dtdurations"},{"id":"custom.width","value":100}]},
     {"matcher":{"id":"byName","options":"Problem"},"properties":[{"id":"custom.cellOptions","value":{"type":"color-text"}},{"id":"color","value":{"mode":"fixed","fixedColor":"red"}}]}])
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

# ---- SOC at a glance: exposure, vulnerabilities, one patch view, email & identity, resilience & human changes (added Dec 2026)
FGJ = 'job="fortigate"'
CE14 = {
  "Windows servers": z_('max(server_os_compliance{state="Updates over 14 days"})'),
  "Laptops 2+ months behind": z_('sum(laptop_os_compliance{state="Cumulative updates 2+ months behind"})'),
  "MarkLogic servers": z_('count(((time() - cabi_linux_security_update_oldest_issued_timestamp{job="linux"}) / 86400 > 14) and on (instance) max by (instance) (node_systemd_unit_state{job="linux",name="MarkLogic.service"}))'),
  "AKS node image (35d+)": z_('count((time() - cabi_aks_nodepool_image_date) / 86400 > 35)'),
  "Firewall / switch firmware": z_(f'count(fortigate_info{{version=~"v?(5|6)\\\\..*|v?7\\\\.[02]\\\\..*"}})') + " + " + z_('count(fortigate_switch_end_of_support_timestamp < time())')}
def _soc_glance(y):
    y = _g_rows([
     ("### Internet exposure\nToday's real attack surface. [AKS Network Map](/d/cabi-aks-network-map) · [Network Map](/d/cabi-network-map)", [
      ("AKS API open to internet", z_('max(aksnet_cluster_info{job="aks-network",private_api="false",authorized_ip_ranges="0"})'), LO(1,1), "1 = the AKS API server accepts connections from any IP. Fix: authorised IP ranges or a private cluster.", "/d/cabi-aks-network-map", "short", 0, "0",
       [{"type":"value","options":{"1":{"text":"OPEN","index":0},"0":{"text":"restricted","index":1}}}]),
      ("NSG rules open to internet", z_('sum(aksnet_nsg_internet_inbound_rules{job="aks-network"})'), LO(1,5), "Azure NSG rules allowing inbound traffic from anywhere.", "/d/cabi-aks-network-map"),
      ("Public hosts without TLS", z_('count(count by (host) (aksnet_ingress_route{job="aks-network",tls="no"}))'), LO(1,1), "AKS ingress hostnames served without HTTPS (e.g. ingest.cabi.org).", "/d/cabi-aks-network-map"),
      ("Unknown APs joining", z_(f'count(fortigate_ap_up{{{FGJ},ap!~"AP-.*"}} == 0)'), LO(1,1), "Access points the FortiGate doesn't know trying to join - remove them and block CAPWAP on the WAN.", "/d/cabi-network-map"),
      ("AKS public IPs", z_('count(aksnet_public_ip_info{job="aks-network"})'), INFO_, "Public IP addresses in the AKS resource groups.", "/d/cabi-aks-network-map"),
      ("Firewall admin fails 24h", z_('sum(login_failures_24h{source="FortiGate",category="Firewall admin login"})'), LO(1,10), "Failed admin logins to the FortiGates.", "/d/cabi-failed-logins"),
      ("Password-spray IPs", z_('count(login_ip_distinct_users_24h{source="Entra ID"} >= 10)'), LO(1,1), "IPs that failed sign-in as 10+ different Entra accounts in 24h.", "/d/cabi-failed-logins"),
      ("MFA failed / blocked 24h", z_('sum(login_failures_24h{source="Entra ID",category=~"MFA failed|Blocked by.*|External security challenge failed"})'), LO(10,100), "Right password, but MFA failed or Conditional Access blocked it.", "/d/cabi-failed-logins")]),
     ("### Vulnerabilities - Nessus and CISA KEV\nThe remediation plan's backlog. [Nessus](/d/cabi-nessus) · [KEV](/d/cabi-kev)", [
      ("Critical findings", z_('sum(nessus_host_findings{severity="critical"})'), LO(1,20), "Critical findings in the latest Nessus scans.", "/d/cabi-nessus"),
      ("High findings", z_('sum(nessus_host_findings{severity="high"})'), LO(1,100), "High findings in the latest Nessus scans.", "/d/cabi-nessus"),
      ("Known-exploited (KEV)", z_('sum(nessus_host_kev_findings)'), LO(1,1), "Findings with a CVE on the CISA Known Exploited list - fix first.", "/d/cabi-kev"),
      ("Hosts with KEV", z_('count(nessus_host_kev_findings > 0)'), LO(1,1), "Hosts with at least one known-exploited vulnerability.", "/d/cabi-kev"),
      ("Hosts with EOL software", z_('count(nessus_host_eol_findings > 0)'), LO(1,5), "Hosts running software the vendor no longer supports.", "/d/cabi-nessus")])], y)
    # trend of critical + high (30 days)
    P.append({"id":nid(),"type":"timeseries","title":"Nessus critical + high - last 30 days","datasource":PROM,"timeFrom":"30d","gridPos":{"x":15,"y":y-4,"w":9,"h":4},
      "description":"Should go down as the remediation plan progresses.","targets":[{"refId":"A","datasource":PROM,"expr":'sum by (severity) (nessus_host_findings{severity=~"critical|high"})',"legendFormat":"{{severity}}","interval":"6h"}],
      "fieldConfig":{"defaults":{"unit":"short","custom":{"lineWidth":2,"fillOpacity":10,"showPoints":"never"}},"overrides":[
        {"matcher":{"id":"byName","options":"critical"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"red"}}]},
        {"matcher":{"id":"byName","options":"high"},"properties":[{"id":"color","value":{"mode":"fixed","fixedColor":"orange"}}]}]},
      "options":{"legend":{"displayMode":"list","placement":"right"},"tooltip":{"mode":"multi"}}})
    # one Cyber Essentials patch view
    y = _g_rows([("### Patching - one Cyber Essentials view\nEverything over the 14-day limit for critical/important security updates, across Windows, laptops, MarkLogic, AKS and network firmware. [Cyber Essentials](/d/cabi-cyber-essentials) · [Heimdal](/d/cabi-heimdal)", [
      ("Devices over the limit", " + ".join(CE14.values()), LO(1,10), "Total across every platform below - each one is a Cyber Essentials Plus fail.", "/d/cabi-cyber-essentials"),
      ("Heimdal compliance", '100 * sum(heimdal_endpoints_compliant) / sum(heimdal_endpoints_active)', HI(90,98), "Checked-in Heimdal endpoints with no critical/important update missing over 14 days.", "/d/cabi-heimdal", "percent", 0, "-")])], y)
    P.append({"id":nid(),"type":"bargauge","title":"Over the 14-day limit, by platform","datasource":PROM,"gridPos":{"x":6,"y":y-4,"w":18,"h":4},
      "description":"Where the Cyber Essentials patching failures are.",
      "targets":[{"refId":chr(65+i),"datasource":PROM,"expr":e,"instant":True,"legendFormat":k} for i,(k,e) in enumerate(CE14.items())],
      "fieldConfig":{"defaults":{"decimals":0,"min":0,"color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":[{"color":"green","value":None},{"color":"red","value":1}]}},"overrides":[]},
      "options":{"orientation":"vertical","displayMode":"basic","showUnfilled":True,"valueMode":"color","namePlacement":"auto","text":{"titleSize":11,"valueSize":16},
        "reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
    y = _g_rows([
     ("### Email, backup resilience and human changes\nPhishing pressure, ransomware readiness and who changed what. [Email security](/d/cabi-email-security) · [Backups](/d/cabi-backups) · [Kubernetes Changes](/d/cabi-aks-changes)", [
      ("Email threats blocked 24h", z_('sum(esg_messages_24h{direction="incoming",category="Threat"})'), INFO_, "Viruses, phishing and sandbox detections blocked by the email gateway.", "/d/cabi-email-security"),
      ("Immutable backup age", 'min(time() - veeam_job_last_success_timestamp{job_name=~"(?i).*immutable.*"}) / 3600', LO(26,48), "Hours since the immutable Veeam copy last succeeded - the ransomware recovery point.", "/d/cabi-backups", "h", 0, "-"),
      ("AWS Recycle Bin rules", z_('count(aws_rbin_rule_retention_days)'), HI(1,1), "Recycle Bin rules protecting EBS snapshots from deletion (0 = deleted snapshots are gone for good).", "/d/cabi-backups"),
      ("AKS backup protected", 'min(aks_backup_instance_protected)', [(None,RD_),(1,OK_)], "Azure Backup protection configured for AKS.", "/d/cabi-backups", "short", 0, "-", [{"type":"value","options":{"1":{"text":"yes","index":0},"0":{"text":"NO","index":1}}}]),
      ("AKS changes by people 24h", z_('count(aks_k8s_change{who_type!~"(?i).*(system|service|azure|controller|node|aks).*"} > time() - 86400)'), INFO_, "Kubernetes changes on AKS made by people (not system accounts) in 24h.", "/d/cabi-aks-changes"),
      ("Azure changes by people 24h", z_('count(aks_azure_change{who!="Azure / service principal"} > time() - 86400)'), INFO_, "Changes to the AKS Azure resources made by people in 24h.", "/d/cabi-aks-changes"),
      ("iOmart failed actions 24h", z_('sum(vcd_audit_events_24h{job="vcd",event_status="FAILURE"})'), LO(1,10), "Failed actions in iOmart Cloud Director (logins, changes) in 24h.", "/d/cabi-iomart-vcd"),
      ("Risky users", z_('max(ms_risky_users_total)'), LO(1,1), "Entra ID users at risk or confirmed compromised.", "/d/cabi-ms-security")])], y)
    P.append({"id":nid(),"type":"table","title":"Most-targeted mailboxes - last 24 hours","datasource":PROM,"gridPos":{"x":0,"y":y,"w":12,"h":6},
      "description":"From the email gateway's most-targeted-recipients report.",
      "targets":[{"refId":"A","datasource":PROM,"expr":'topk(8, max by (item) (esg_report_value{report="most-targeted-recipients"}))',"instant":True,"format":"table"}],
      "transformations":[{"id":"organize","options":{"excludeByName":{"Time":True},"renameByName":{"item":"Recipient","Value":"Messages"}}}],
      "options":{"showHeader":True,"cellHeight":"sm","sortBy":[{"displayName":"Messages","desc":True}]},"fieldConfig":{"defaults":{"noValue":"No data"},"overrides":[]}})
    def _sx_table(title, targets, x, yy, w, h, desc, order, rename, ov=(), sort=None, nov="Nothing to show"):
        P.append({"id":nid(),"type":"table","title":title,"description":desc,"datasource":PROM,"gridPos":{"x":x,"y":yy,"w":w,"h":h},
          "targets":[{"refId":chr(65+i),"datasource":PROM,"expr":e,"instant":True,"format":"table"} for i,e in enumerate(targets)],
          "transformations":([{"id":"merge","options":{}}] if len(targets)>1 else [])+[{"id":"filterFieldsByName","options":{"include":{"names":order}}},
             {"id":"organize","options":{"renameByName":rename,"indexByName":{k:i for i,k in enumerate(order)}}}],
          "options":{"showHeader":True,"cellHeight":"sm","sortBy":sort or [],"footer":{"show":False}},
          "fieldConfig":{"defaults":{"custom":{"filterable":True,"align":"left"},"noValue":nov},"overrides":list(ov)}})
    WHEN = lambda n: {"matcher":{"id":"byName","options":n},"properties":[{"id":"unit","value":"dateTimeAsLocal"},{"id":"custom.width","value":150}]}
    _sx_table("Admin accounts without MFA", ['max by (user) (secextra_admin_without_mfa{job="secextra"})'], 12, y, 12, 6,
      "Admin accounts with no MFA method registered (Entra authentication methods report). Register MFA or remove the admin role.",
      ["user"], {"user":"Admin account"}, nov="None - every admin has MFA")
    y += 6
    y = _g_rows([("### Identity and change control\nPrivileged roles, MFA coverage, app secrets and firewall configuration changes (hourly, read-only). "
                  "[Microsoft Security](/d/cabi-ms-security) · [Entra credentials](/d/cabi-entra-credentials) · [FortiAnalyzer](/d/cabi-fortianalyzer)", [
      ("Privileged role changes 7d", z_('max(secextra_privileged_role_changes{job="secextra",period="7d"})'), LO(1,5), "Changes to privileged Entra roles (Global Admin, Security Admin, ...) in the last 7 days.", "/d/cabi-ms-security"),
      ("Global Administrators", 'max(secextra_role_members{job="secextra",role="Global Administrator"})', [(None,OK_),(5,AM_),(8,RD_)], "Accounts holding Global Administrator now (aim for 2-4 incl. break-glass).", "/d/cabi-ms-security", "short", 0, "-"),
      ("Admins without MFA", z_('max(secextra_admins_without_mfa{job="secextra"})'), LO(1,1), "Admin accounts with no MFA method registered.", "/d/cabi-ms-security"),
      ("Users with MFA", '100 * max(secextra_users_mfa_registered{job="secextra"}) / max(secextra_users{job="secextra",type="member"})', HI(90,98), "Member users with an MFA method registered.", "/d/cabi-ms-security", "percent", 0, "-"),
      ("Apps needing renewal 30d", z_('max(secextra_apps_need_renewal{job="secextra",within="30d"})'), LO(1,3), "Apps whose NEWEST secret/certificate expires within 30 days - they stop working unless renewed.", "/d/cabi-entra-credentials"),
      ("Expired secrets still attached", z_('max(secextra_app_credentials{job="secextra",state="expired_still_attached"})'), LO(50,500), "Expired secrets/certificates left on app registrations - clean-up (credential sprawl). See the table for the worst apps.", "/d/cabi-entra-credentials"),
      ("FortiGate changes 24h", z_('max(secextra_fortigate_config_changes_total{job="secextra",period="24h"})'), INFO_, "Configuration changes on the FortiGates in the last 24 hours (FortiAnalyzer event log).", "/d/cabi-fortianalyzer"),
      ("FortiGate changes 7d", z_('max(secextra_fortigate_config_changes_total{job="secextra",period="7d"})'), INFO_, "Configuration changes on the FortiGates in the last 7 days.", "/d/cabi-fortianalyzer")])], y)
    _sx_table("Privileged role changes - last 7 days", ['max by (activity, role, target, by, result, privileged) (secextra_role_change{job="secextra"}) * 1000'], 0, y, 12, 8,
      "Role assignments added/removed in Entra ID (directory audit log). Privileged = Global Admin, Security Admin, User Admin and similar.",
      ["Value","activity","role","target","by","result"], {"Value":"When","activity":"Change","role":"Role","target":"Who got / lost it","by":"Done by","result":"Result"},
      ov=[WHEN("When")], sort=[{"displayName":"When","desc":True}], nov="No role changes in 7 days")
    _sx_table("FortiGate configuration changes - last 7 days", ['max by (device, user, ui, action, path, object, attribute) (secextra_fortigate_config_change{job="secextra"}) * 1000'], 12, y, 12, 8,
      "Who changed what on the FortiGates (FortiAnalyzer). Check each matches a change request.",
      ["Value","device","user","ui","action","path","object","attribute"], {"Value":"When","device":"FortiGate","user":"Admin","ui":"From","action":"Action","path":"Setting","object":"Object","attribute":"Change"},
      ov=[WHEN("When")], sort=[{"displayName":"When","desc":True}], nov="No changes in 7 days")
    y += 8
    _sx_table("Entra apps - newest secret/certificate expiring or expired", ['max by (app, type, credentials) (secextra_app_latest_credential_expiry_timestamp{job="secextra"}) * 1000',
                '(max by (app, type, credentials) (secextra_app_latest_credential_expiry_timestamp{job="secextra"}) - time()) / 86400'], 0, y, 8, 7,
      "Apps whose newest credential expires within 90 days (or expired in the last 180). Negative = already expired: the app no longer authenticates - renew it or delete the app if unused.",
      ["app","type","Value #B","Value #A"], {"app":"App","type":"Type","Value #A":"Newest expires","Value #B":"Days left"},
      ov=[WHEN("Newest expires"), {"matcher":{"id":"byName","options":"Days left"},"properties":[{"id":"decimals","value":0},{"id":"custom.width","value":80},{"id":"custom.cellOptions","value":{"type":"color-background","mode":"basic"}},
          {"id":"color","value":{"mode":"thresholds"}},{"id":"thresholds","value":{"mode":"absolute","steps":[{"color":"red","value":None},{"color":"orange","value":0},{"color":"green","value":30}]}}]}],
      sort=[{"displayName":"Days left","desc":False}], nov="Nothing expiring within 90 days")
    _sx_table("Credential sprawl - apps with the most expired secrets", ['max by (app) (secextra_app_expired_credentials{job="secextra"})', 'max by (app) (secextra_app_credentials_total{job="secextra"})',
                'max by (app) (secextra_app_registrations_named{job="secextra"})'], 8, y, 6, 7,
      "Expired secrets/certificates still attached, grouped by app name (Registrations = how many app registrations share that name).",
      ["app","Value #C","Value #A","Value #B"], {"app":"App name","Value #C":"Registrations","Value #A":"Expired","Value #B":"Total"}, sort=[{"displayName":"Expired","desc":True}])
    _sx_table("Who holds the privileged roles", ['max by (role, member, kind) (secextra_role_member{job="secextra"})'], 14, y, 10, 7,
      "Current members of the privileged Entra roles. Review quarterly: remove anyone who no longer needs the role.",
      ["role","member","kind"], {"role":"Role","member":"Member","kind":"Type"}, sort=[{"displayName":"Role","desc":False}])
    y += 7 - 6
    return y + 6
_g_insert_before("### Endpoint & server security posture", _soc_glance)

# ---- Executive team failed sign-ins (added Dec 2026) - tiles in section 1 (act now), table at the top of section 2
EXEC_RE="(?i)(|.*[^a-z.])(a[.]robinson|c[.]mcnamara|d[.]elger|d[.]croft|g[.]pitts|l[.]kimutai|l[.]copsey|p[.]ombonyo|s[.]brannan|s[.]holmes|u[.]kuhlmann)(|@.*)"
_XL='job="logins"'; _XENT=f'(max(login_section_ok{{{_XL},section="entra"}}) - 1)'; _XFL="/d/cabi-failed-logins"
_XNC=[{"type":"value","options":{"-1":{"text":"Not connected","color":"text","index":0}}}]
_g_tile("Exec failed sign-ins 24h", f'sum(login_exec_failures_24h{{{_XL}}}) or {_XENT}', 0, 0, 3, [(None,"green"),(1,"red")],
        "Failed Entra ID sign-ins to executive team accounts in 24h. Emailed to the SOC team. Click for who and from where.", _XFL, nov="0", maps=_XNC)
_g_tile("Exec MFA failed / blocked", f'sum(login_exec_risky_24h{{{_XL}}}) or {_XENT}', 0, 0, 3, [(None,"green"),(1,"red")],
        "Executive accounts where MFA failed or the sign-in was blocked / locked - the password may be known to someone else.", _XFL, nov="0", maps=_XNC)
_g_tile("Exec AD failed logons", f'sum(addc_recent_failed_logons{{job="ad-dc",account=~"{EXEC_RE}"}}) or vector(0)', 0, 0, 3, [(None,"green"),(1,"orange")],
        "Recent failed Windows logons for executive AD accounts (domain controllers).", _XFL, nov="0")
_xc=lambda n,props: {"matcher":{"id":"byName","options":n},"properties":props}
_XR1={"mode":"absolute","steps":[{"color":"green","value":None},{"color":"red","value":1}]}
P.append({"id":nid(),"type":"table","title":"Executive team - failed sign-ins (24h)","datasource":PROM,"gridPos":{"x":0,"y":0,"w":24,"h":13},
  "description":"Every executive account, worst first (Entra ID, interrupts excluded). Red = failed sign-ins; 'MFA failed / blocked' is the urgent one. Detail: Failed logins > Executive team.",
  "targets":[{"refId":r,"datasource":PROM,"expr":f'max by (user,name) ({mt}{{{_XL}}}){x}',"instant":True,"format":"table"} for r,mt,x in
     (("A","login_exec_failures_24h",""),("B","login_exec_failures_15m",""),("C","login_exec_risky_24h",""),("D","login_exec_ips_24h",""),("E","login_exec_countries_24h",""),("F","login_exec_last_failure_timestamp"," * 1000"))],
  "transformations":[{"id":"merge","options":{}},{"id":"filterFieldsByName","options":{"include":{"names":["name","user","Value #A","Value #B","Value #C","Value #D","Value #E","Value #F"]}}},
     {"id":"organize","options":{"renameByName":{"name":"Name","user":"Account","Value #A":"Failures 24h","Value #B":"Last 15 min","Value #C":"MFA failed / blocked","Value #D":"Source IPs","Value #E":"Countries","Value #F":"Last failure"},
      "indexByName":{"name":0,"user":1,"Value #A":2,"Value #B":3,"Value #C":4,"Value #D":5,"Value #E":6,"Value #F":7}}}],
  "options":{"showHeader":True,"cellHeight":"sm","sortBy":[{"displayName":"Failures 24h","desc":True}],"footer":{"show":False}},
  "fieldConfig":{"defaults":{"custom":{"filterable":True,"align":"left"},"noValue":"Entra ID not connected - or the collector has not run since the exec section was added",
     "links":[{"title":"Open Failed logins","url":_XFL}]},
   "overrides":[_xc(c,[{"id":"decimals","value":0},{"id":"color","value":{"mode":"thresholds"}},{"id":"thresholds","value":_XR1},{"id":"custom.cellOptions","value":{"type":"color-background","mode":"basic"}},{"id":"custom.width","value":150}])
                for c in ("Failures 24h","Last 15 min","MFA failed / blocked")]+
               [_xc("Last failure",[{"id":"unit","value":"dateTimeAsLocal"},{"id":"custom.width","value":160}]),_xc("Name",[{"id":"custom.width","value":220}])]}})
# ---- SOC layout: one Grafana row per section, every panel placed by name (added Dec 2026). Collapse any section with its row title.
def _key(p):
    if p.get("title"): return p["title"]
    t = (p.get("targets") or [{}])[0].get("legendFormat")
    if t: return t
    return (p.get("options", {}).get("content", "").split("\n")[0]).strip()
_by = {}
for p in P: _by.setdefault(_key(p), []).append(p)
def _take(k):
    lst = _by.get(k) or []
    if not lst: print("layout: no panel called", repr(k)); return None
    return lst.pop(0)
_HDR = next(p for p in P if p.get("type") == "text" and "CABI SOC" in p.get("options", {}).get("content", ""))
_HDR["options"]["content"] = ("### CABI SOC - security operations\n"
  "Work top to bottom: **1 Alerts and incidents** (act now) · **2 Identity and access** · **3 Internet exposure and network** · **4 Endpoints and devices** · "
  "**5 Vulnerabilities** · **6 Patching and Cyber Essentials** · **7 Email, apps and backups** · **8 Changes and data feeds**. Click a section title to fold it away.  \n"
  "[Microsoft Security](/d/cabi-ms-security) · [Trend](/d/cabi-tv1) · [FortiClient](/d/cabi-forticlient) · [FortiAnalyzer](/d/cabi-fortianalyzer) · [Failed logins](/d/cabi-failed-logins) · "
  "[Nessus](/d/cabi-nessus) · [KEV](/d/cabi-kev) · [Heimdal](/d/cabi-heimdal) · [Cyber Essentials](/d/cabi-cyber-essentials) · [Email security](/d/cabi-email-security) · "
  "[AKS Network Map](/d/cabi-aks-network-map) · [Security Map](/d/cabi-security-map) · [NOC](/d/cabi-noc)")
_HDR["gridPos"] = {"x": 0, "y": 0, "w": 24, "h": 3}
# section: (title, [tile names - 8 per row], [(other panel name, width, height) - packed left to right])
SECTIONS = [
 ("1. Alerts and incidents - work these first",
  ["Security alerts", "Defender incidents", "Trend alerts (high)", "FAZ high/crit 24h", "Malware 30d", "Exec failed sign-ins 24h", "Exec MFA failed / blocked", "Exec AD failed logons"],
  [("Security alerts firing", 24, 7), ("Defender incidents (open)", 8, 10), ("Trend Vision One workbench (open)", 8, 10),
   ("FortiAnalyzer high / critical (24h)", 8, 10), ("Malware detections (30 days)", 24, 8)]),
 ("2. Identity and access - sign-ins, admins, MFA",
  ["Failed sign-ins 24h", "Password-spray IPs", "Locked / bad-IP blocks", "MFA failed / blocked 24h", "AD lockouts 24h", "AD failed logons 24h", "Risky users",
   "Leavers with a laptop", "Global Administrators", "Privileged role changes 7d", "Admins without MFA", "Users with MFA"],
  [("Executive team - failed sign-ins (24h)", 24, 13), ("Admin accounts without MFA", 6, 8), ("Risky users (Entra ID)", 6, 8), ("Privileged role changes - last 7 days", 12, 8), ("Who holds the privileged roles", 24, 7)]),
 ("3. Internet exposure and network",
  ["AKS API open to internet", "NSG rules open to internet", "Public hosts without TLS", "AKS public IPs", "Unknown APs joining", "Firewall admin fails 24h",
   "FortiGate changes 24h", "FortiGate changes 7d"],
  [("FortiGate configuration changes - last 7 days", 24, 8)]),
 ("4. Endpoints and devices - agents, risk, compliance",
  ["Secure Score", "Exposure score", "High-risk machines", "Intune non-compliant", "FortiClient problems", "Trend problems", "Laptop agent compliance",
   "Laptops: no Trend", "Laptops: no FortiClient", "Servers: no Trend", "Servers: no Heimdal", "Servers: unsupported OS", "Laptops: unsupported Windows"],
  [("High-risk machines (Defender)", 8, 9), ("Endpoints with problems (FortiClient + Trend)", 16, 9), ("Devices missing a security agent (laptops + servers)", 24, 9)]),
 ("5. Vulnerabilities - Nessus and known-exploited (KEV)",
  ["Critical findings", "High findings", "Known-exploited (KEV)", "Hosts with KEV", "Hosts with EOL software", "EOL + exploited"],
  [("Nessus critical + high - last 30 days", 6, 4), ("Nessus priority: EOL hosts with exploited vulnerabilities", 24, 9)]),
 ("6. Patching and Cyber Essentials - the 14-day rule",
  ["Devices over the limit", "Heimdal compliance", "Servers: updates >14 days", "Laptops: patches 2+ months",
   "CE 1 Firewalls", "CE 2 Secure config", "CE 3 Security updates", "CE 4 User access", "CE 5 Malware", "CE MFA coverage",
   "ML security updates (crit/imp)", "ML oldest security update", "ML servers over 14 days", "ML reboot needed",
   "ML servers reporting", "ML longest uptime", "ML longest since patched", "ML update check failing"],
  [("Over the 14-day limit, by platform", 24, 4), ("Unsupported or unpatched (laptops + servers)", 12, 9), ("MarkLogic servers - patching and reboots", 12, 9)]),
 ("7. Email, apps and backups",
  ["Email threats blocked 24h", "Apps needing renewal 30d", "Expired secrets still attached", "Immutable backup age", "AWS Recycle Bin rules", "AKS backup protected"],
  [("Most-targeted mailboxes - last 24 hours", 8, 7), ("Entra apps - newest secret/certificate expiring or expired", 10, 7),
   ("Credential sprawl - apps with the most expired secrets", 6, 7)]),
 ("8. Changes and data feeds",
  ["AKS changes by people 24h", "Azure changes by people 24h", "iOmart failed actions 24h"],
  [("Security alert volume (new in last 24h)", 16, 8), ("Security feeds", 8, 8)]),
]
_out = [_HDR]; _y = 3
for title, tiles, others in SECTIONS:
    _out.append({"id": nid(), "type": "row", "title": title, "collapsed": False, "gridPos": {"x": 0, "y": _y, "w": 24, "h": 1}, "panels": []}); _y += 1
    # tiles: 8 per row (w3 h4); a short last row is centred-left as is
    placed = [p for p in (_take(k) for k in tiles) if p]
    tw = 3 if len(placed) > 8 else 24 // max(len(placed), 1)
    per = 24 // tw
    for i, p in enumerate(placed):
        if p.get("type") == "stat":
            if p.get("title") and len(p.get("targets") or []) == 1:      # older tiles: title -> name inside the tile
                p["targets"][0]["legendFormat"] = p["title"]; p["title"] = ""
            p["options"]["textMode"] = "value_and_name"; p["options"]["text"] = {"titleSize": 13, "valueSize": 26}
            p["options"]["justifyMode"] = "center"; p["options"]["wideLayout"] = False
        p["gridPos"] = {"x": (i % per) * tw, "y": _y + (i // per) * 4, "w": tw, "h": 4}; _out.append(p)
    # the 30-day Nessus trend sits beside the vulnerability tiles
    _y += ((len(placed) + per - 1) // per) * 4
    # every table / chart gets its own full-width row so the columns are readable
    for k, w, h in others:
        p = _take(k)
        if not p: continue
        h = 8 if p.get("type") in ("timeseries", "bargauge") else max(h, 9)
        p["gridPos"] = {"x": 0, "y": _y, "w": 24, "h": h}; _out.append(p); _y += h
# old section header text panels are replaced by the rows; duplicate tiles left over are dropped
_dropped = [k for k, v in _by.items() for p in v]
print("layout: not placed (duplicates / old headers):", _dropped)
P[:] = _out

d={"title":"SOC - security operations","uid":"cabi-soc","tags":["soc","security","cabi"],"timezone":"browser","editable":True,"schemaVersion":39,"version":1,
   "refresh":"1m","time":{"from":"now-7d","to":"now"},"graphTooltip":0,
   "links":[{"title":"NOC","type":"link","url":"/d/cabi-noc","icon":"dashboard"},{"title":"Security dashboards","type":"dashboards","tags":["security"],"asDropdown":True}],
   "templating":{"list":[]},"annotations":{"list":[]},"panels":P}
json.dump(d,open('soc-dashboard.json','w'),indent=2,ensure_ascii=False); print(len(P),'panels')

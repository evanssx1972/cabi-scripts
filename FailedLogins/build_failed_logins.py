import json
PROM={"type":"prometheus","uid":"PBFA97CFB590B2093"}
P=[]; n=[0]
def nid(): n[0]+=1; return n[0]
def tile(name,expr,x,y,steps,desc,link=None,maps=None,nov="0",w=4,h=4,unit="short"):
    P.append({"id":nid(),"type":"stat","title":"","description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":h},
      "targets":[{"refId":"A","datasource":PROM,"expr":expr,"instant":True,"legendFormat":name}],
      "fieldConfig":{"defaults":{"unit":unit,"decimals":0,"noValue":nov,"mappings":maps or [],"color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":steps},
         **({"links":[{"title":"Show details","url":link,"oneClick":True}]} if link else {})},"overrides":[]},
      "options":{"colorMode":"background","graphMode":"none","textMode":"value_and_name","justifyMode":"center","text":{"titleSize":15,"valueSize":30},
        "reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
def table(title,targets,x,y,w,h,desc,order,rename,ov=(),sort=None,nov="Nothing in the last 24 hours"):
    P.append({"id":nid(),"type":"table","title":title,"description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":h},
      "targets":[{"refId":chr(65+i),"datasource":PROM,"expr":e,"instant":True,"format":"table"} for i,e in enumerate(targets)],
      "transformations":([{"id":"merge","options":{}}] if len(targets)>1 else [])+[
         {"id":"filterFieldsByName","options":{"include":{"names":order}}},
         {"id":"organize","options":{"renameByName":rename,"indexByName":{k:i for i,k in enumerate(order)}}}],
      "options":{"showHeader":True,"cellHeight":"sm","sortBy":sort or [],"footer":{"show":False}},
      "fieldConfig":{"defaults":{"custom":{"filterable":True,"align":"left"},"noValue":nov},"overrides":list(ov)}})
def col(name,props): return {"matcher":{"id":"byName","options":name},"properties":props}
def amb(a,b): return [{"color":"green","value":None},{"color":"orange","value":a},{"color":"red","value":b}]
BLUE=[{"color":"blue","value":None}]
AD='addc_auth_failures_total{job="ad-dc"'
def ad(t,r="24h"): return f'sum(increase({AD},type="{t}"}}[{r}]))'
L='job="logins"'
NOTSET=[{"type":"value","options":{"-1":{"text":"Not connected","color":"text","index":0}}}]
# header
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":0,"w":24,"h":3},"options":{"mode":"markdown","content":
 "### Failed logins - last 24 hours\n**Active Directory** (all DCs: failed logons, Kerberos, NTLM, lockouts) · **Entra ID** sign-ins (reason, app, country) · **FortiGate** (firewall admin logins, Wi-Fi 802.1X, IPsec VPN) · **Grafana**. "
 "Entra ID 'interrupts' (MFA prompts, 'stay signed in?') are not counted as failures. Click a tile for its details. **Executive team accounts are highlighted red.**  [SOC](/d/cabi-soc) · [NOC](/d/cabi-noc) · [Microsoft](/d/cabi-ms-security) · [Network](/d/cabi-network-hq)"}})
VP=lambda i: f"/d/cabi-failed-logins?${{__url_time_range}}&viewPanel={i}"
# tiles (links filled in after the tables exist)
T=[("AD failed logons",ad("logon"),amb(500,5000),"Failed Windows logons recorded on the domain controllers (event 4625), all sites."),
   ("AD Kerberos failures",ad("kerberos"),amb(1000,10000),"Kerberos pre-authentication failures (event 4771) - usually wrong/old passwords, sometimes password guessing."),
   ("AD NTLM failures",ad("ntlm"),amb(500,5000),"NTLM credential validation failures (event 4776)."),
   ("AD lockouts",ad("lockout"),amb(1,20),"Accounts locked out (event 4740)."),
   ("Entra failed sign-ins",f'sum(login_failures_24h{{{L},source="Entra ID",kind="failure"}}) or (max(login_section_ok{{{L},section="entra"}}) - 1)',amb(200,1000),
    "Failed Entra ID (Microsoft 365 / Azure) sign-ins, interrupts excluded. 'Not connected' = the security app still needs AuditLog.Read.All."),
   ("Password-spray IPs",f'count(login_ip_distinct_users_24h{{{L},source="Entra ID"}} >= 10) or (max(login_section_ok{{{L},section="entra"}}) - 1)',[{"color":"green","value":None},{"color":"red","value":1}],
    "Source IPs that failed to sign in as 10 or more different Entra ID accounts in 24 hours."),
   ("Locked / bad-IP blocks",f'sum(login_failures_24h{{{L},source="Entra ID",category="Locked out / malicious IP blocked"}}) or (max(login_section_ok{{{L},section="entra"}}) - 1)',amb(1,20),
    "Sign-ins Entra ID blocked because the account was locked out (repeated bad passwords) or the IP is known for malicious activity."),
   ("MFA failed / blocked",f'sum(login_failures_24h{{{L},source="Entra ID",category=~"MFA failed|Blocked by.*|External security challenge failed"}}) or (max(login_section_ok{{{L},section="entra"}}) - 1)',amb(10,100),
    "Right password but MFA failed or Conditional Access / security defaults blocked the sign-in - worth checking who."),
   ("Firewall admin logins",f'sum(login_failures_24h{{{L},source="FortiGate",category="Firewall admin login"}})',amb(1,10),"Failed admin logins to the FortiGates (HQ and Silwood)."),
   ("Wi-Fi 802.1X failures",f'sum(login_failures_24h{{{L},source="FortiGate",category="Wi-Fi 802.1X (RADIUS)"}})',amb(100,1000),"Wireless clients that failed 802.1X (RADIUS) authentication."),
   ("IPsec VPN failures",f'sum(login_failures_24h{{{L},source="FortiGate",category=~"IPsec VPN.*"}})',amb(1000,5000),
    "IPsec VPN negotiations that failed - mostly internet scanners and misconfigured clients."),
   ("Grafana failed logins",'sum(increase(grafana_authn_authn_failed_login_total[24h]))',amb(5,50),"Failed logins to this Grafana.")]
for i,(nm,e,st,d) in enumerate(T): tile(nm,e,(i%6)*4,3+(i//6)*4,st,d,maps=NOTSET)
tiles=P[1:]
# trend
P.append({"id":nid(),"type":"timeseries","title":"Failed logins per 15 minutes","datasource":PROM,"gridPos":{"x":0,"y":11,"w":24,"h":9},
  "description":"All sources on one timeline. A sudden spike on one line is the thing to look at (password spraying, a service account with an old password, a scanner).",
  "targets":[{"refId":"A","datasource":PROM,"expr":f'sum by (type) (increase({AD}}}[15m]))',"legendFormat":"AD {{type}}"},
             {"refId":"B","datasource":PROM,"expr":f'sum(login_failures_15m{{{L},source="Entra ID",kind="failure"}})',"legendFormat":"Entra ID"},
             {"refId":"C","datasource":PROM,"expr":f'sum by (category) (login_failures_15m{{{L},source="FortiGate"}})',"legendFormat":"FortiGate {{category}}"},
             {"refId":"D","datasource":PROM,"expr":'sum(increase(grafana_authn_authn_failed_login_total[15m]))',"legendFormat":"Grafana"}],
  "fieldConfig":{"defaults":{"unit":"short","decimals":0,"min":0,"custom":{"fillOpacity":10,"lineWidth":2,"showPoints":"never"}},"overrides":[]},
  "options":{"legend":{"displayMode":"table","placement":"right","calcs":["max","sum"]},"tooltip":{"mode":"multi","sort":"desc"}}})
# AD
table("AD - accounts with recent failed logons",['addc_recent_failed_logons{job="ad-dc"}'],0,20,12,9,
  "Accounts the domain controllers saw failing to log on recently, and from where. One account failing from many places = guessing; one place, steady = an old saved password.",
  ["account","source_ip","dc","site","Value"],{"account":"Account","source_ip":"Source","dc":"DC","site":"Site","Value":"Failures"},sort=[{"displayName":"Failures","desc":True}],nov="No recent failed logons")
table("AD - failures by domain controller (24h)",[f'sum by (dc) (increase({AD},type="{t}"}}[24h]))' for t in ("logon","kerberos","ntlm","lockout")],12,20,12,9,
  "Which DCs see the failures (roughly: which site).",["dc","Value #A","Value #B","Value #C","Value #D"],
  {"dc":"DC","Value #A":"Failed logons","Value #B":"Kerberos","Value #C":"NTLM","Value #D":"Lockouts"},
  ov=[col(c,[{"id":"decimals","value":0}]) for c in ("Failed logons","Kerberos","NTLM","Lockouts")],sort=[{"displayName":"Kerberos","desc":True}])
# Entra
NC="Entra ID not connected yet (needs AuditLog.Read.All) - or nothing in 24h"
table("Entra ID - failures by reason (24h)",[f'login_failures_24h{{{L},source="Entra ID"}}'],0,29,8,9,"Why sign-ins failed. Interrupts are normal prompts, not attacks.",
  ["category","kind","Value"],{"category":"Reason","kind":"Type","Value":"Count"},sort=[{"displayName":"Count","desc":True}],nov=NC,
  ov=[col("Type",[{"id":"custom.cellOptions","value":{"type":"color-text"}},{"id":"mappings","value":[{"type":"value","options":{"interrupt":{"text":"interrupt","color":"text"},"failure":{"text":"failure","color":"orange"}}}]}]),col("Count",[{"id":"decimals","value":0}])])
table("Entra ID - most-failing accounts (24h)",[f'login_top_user_24h{{{L},source="Entra ID"}}'],8,29,8,9,"Top 25 accounts by failed sign-ins (interrupts excluded).",
  ["user","Value"],{"user":"Account","Value":"Failures"},sort=[{"displayName":"Failures","desc":True}],nov=NC)
table("Entra ID - source IPs (24h)",[f'login_top_ip_24h{{{L},source="Entra ID"}}',f'login_ip_distinct_users_24h{{{L},source="Entra ID"}}'],16,29,8,9,
  "Top 25 IPs by failed sign-ins. 'Accounts tried' of 10+ from one IP = password spraying.",["ip","country","Value #A","Value #B"],
  {"ip":"IP","country":"Country","Value #A":"Failures","Value #B":"Accounts tried"},sort=[{"displayName":"Failures","desc":True}],nov=NC,
  ov=[col("Accounts tried",[{"id":"custom.cellOptions","value":{"type":"color-text"}},{"id":"thresholds","value":{"mode":"absolute","steps":[{"color":"text","value":None},{"color":"orange","value":3},{"color":"red","value":10}]}}])])
P.append({"id":nid(),"type":"bargauge","title":"Entra ID - failed sign-ins by country (24h)","datasource":PROM,"gridPos":{"x":0,"y":38,"w":8,"h":9},
  "description":"Where failed sign-ins came from. Countries you have no staff in deserve a look.",
  "targets":[{"refId":"A","datasource":PROM,"expr":f'sort_desc(topk(12, login_entra_failures_by_country_24h{{{L}}}))',"instant":True,"legendFormat":"{{country}}"}],
  "fieldConfig":{"defaults":{"unit":"short","decimals":0,"min":0,"color":{"mode":"fixed","fixedColor":"orange"},"noValue":NC},"overrides":[]},
  "options":{"orientation":"horizontal","displayMode":"basic","showUnfilled":True,"reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
# FortiGate
table("FortiGate - source IPs (recent failures)",[f'login_top_ip_recent{{{L},source="FortiGate"}}'],8,38,16,9,
  "Where the most recent FortiGate failures came from (newest 100 per type).",["category","ip","country","Value"],
  {"category":"Type","ip":"Source IP","country":"Country","Value":"Recent failures"},sort=[{"displayName":"Recent failures","desc":True}])
# recent, all sources
table("Recent failed logins (Entra ID + FortiGate)",[f'login_recent_failure{{{L}}} * 1000'],0,47,24,11,
  "Newest failures, all sources (AD detail is in the AD table above). Device = app for Entra ID, firewall for FortiGate.",
  ["Value","source","category","user","ip","country","device","reason"],
  {"Value":"When","source":"Source","category":"Type","user":"Account","ip":"IP","country":"Country","device":"App / device","reason":"Reason"},
  ov=[col("When",[{"id":"unit","value":"dateTimeAsLocal"},{"id":"custom.width","value":160}]),col("Source",[{"id":"custom.width","value":90}])],sort=[{"displayName":"When","desc":True}])
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":58,"w":24,"h":3},"options":{"mode":"markdown","content":
 "**Sources:** AD = existing domain-controller collector (`job=ad-dc`). Entra ID = Microsoft Graph sign-in logs, FortiGate = FortiAnalyzer log search - CronJob `monitoring/login-collector` every 15 minutes (read-only). "
 "Grafana = its own metrics. Not covered yet: VPN user wrong-password failures (handled by the NPS/RADIUS server), Linux SSH. Alerts: AD spikes (existing), Entra spike / password spray / smart lockouts, firewall admin login failures, collector down."}})
# tile links -> detail panels
byt={p.get("title"):p["id"] for p in P}
L2={"AD failed logons":"AD - failures by domain controller (24h)","AD Kerberos failures":"AD - failures by domain controller (24h)","AD NTLM failures":"AD - failures by domain controller (24h)",
    "AD lockouts":"AD - accounts with recent failed logons","Entra failed sign-ins":"Entra ID - failures by reason (24h)","Password-spray IPs":"Entra ID - source IPs (24h)",
    "Locked / bad-IP blocks":"Entra ID - most-failing accounts (24h)","MFA failed / blocked":"Recent failed logins (Entra ID + FortiGate)",
    "Firewall admin logins":"Recent failed logins (Entra ID + FortiGate)","Wi-Fi 802.1X failures":"FortiGate - source IPs (recent failures)",
    "IPsec VPN failures":"FortiGate - source IPs (recent failures)","Grafana failed logins":"Failed logins per 15 minutes"}
for t in tiles:
    nm=t["targets"][0]["legendFormat"]
    t["fieldConfig"]["defaults"]["links"]=[{"title":f"Show {L2[nm]}","url":VP(byt[L2[nm]]),"oneClick":True}]
# ---- Executive team (added Dec 2026): own section near the top + exec accounts highlighted red in every account table
EXEC_RE="(?i)(|.*[^a-z.])(a[.]robinson|c[.]mcnamara|d[.]elger|d[.]croft|g[.]pitts|l[.]kimutai|l[.]copsey|p[.]ombonyo|s[.]brannan|s[.]holmes|u[.]kuhlmann)(|@.*)"
EXH=30
for p in P:
    if p["gridPos"]["y"]>=3: p["gridPos"]["y"]+=EXH
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":31,"w":24,"h":2},"options":{"mode":"markdown","content":
 "### All failed logins - last 24 hours\nActive Directory, Entra ID, FortiGate and Grafana, every account."}})
ENT=f'(max(login_section_ok{{{L},section="entra"}}) - 1)'
RED1=[{"color":"green","value":None},{"color":"red","value":1}]
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":3,"w":24,"h":2},"options":{"mode":"markdown","content":
 "### Executive team - failed sign-ins\nAndy Robinson · Caroline McNamara · Daniel Elger · Debbie Croft · Gary Pitts · Leonard Kimutai · Linda Copsey · Phyllis Engefu Ombonyo · Samantha Brannan · Sarah Holmes · Ulrich Kuhlmann. "
 "**Any red here is emailed to the SOC team.** Their accounts are also shown in red in the tables further down."}})
for i,(nm,e,st,d) in enumerate([
  ("Exec failed sign-ins 24h",f'sum(login_exec_failures_24h{{{L}}}) or {ENT}',RED1,"Failed Entra ID sign-ins to executive team accounts in 24h (interrupts such as MFA prompts excluded)."),
  ("Execs affected",f'count(login_exec_failures_24h{{{L}}} > 0) or (0 * sum(login_exec_failures_24h{{{L}}})) or {ENT}',RED1,"How many of the 11 executive accounts had a failed sign-in in 24h."),
  ("Exec MFA failed / blocked",f'sum(login_exec_risky_24h{{{L}}}) or {ENT}',RED1,"MFA failed, Conditional Access / security defaults blocked, or account locked / malicious IP - the password may be known to someone else."),
  ("Exec failures last 15 min",f'sum(login_exec_failures_15m{{{L}}}) or {ENT}',RED1,"Executive failed sign-ins in the latest 15-minute collection."),
  ("Exec AD failed logons",f'sum(addc_recent_failed_logons{{job="ad-dc",account=~"{EXEC_RE}"}}) or vector(0)',[{"color":"green","value":None},{"color":"orange","value":1}],
   "Recent failed Windows logons for executive AD accounts, seen by the domain controllers (usually an old saved password on a device)."),
  ("Exec accounts watched",f'count(login_exec_failures_24h{{{L}}}) or {ENT}',BLUE,"Executive accounts the collector is checking (should be 11).")]):
    tile(nm,e,i*4,5,st,d,maps=NOTSET)
EXT=P[-6:]
ACC_RED={"id":"mappings","value":[{"type":"regex","options":{"pattern":EXEC_RE.replace("(?i)","(?i)^")+"$","result":{"color":"red","index":0}}},{"type":"regex","options":{"pattern":".*","result":{"color":"transparent","index":1}}}]}
ACC_BG={"id":"custom.cellOptions","value":{"type":"color-background","mode":"basic"}}
WHENC=lambda n: col(n,[{"id":"unit","value":"dateTimeAsLocal"},{"id":"custom.width","value":160}])
table("Executive team - failed sign-ins (24h)",[f'max by (user,name) (login_exec_failures_24h{{{L}}})',f'max by (user,name) (login_exec_risky_24h{{{L}}})',
   f'max by (user,name) (login_exec_ips_24h{{{L}}})',f'max by (user,name) (login_exec_countries_24h{{{L}}})',f'max by (user,name) (login_exec_last_failure_timestamp{{{L}}}) * 1000',
   f'max by (user,name) (login_exec_failures_15m{{{L}}})'],0,9,24,13,
  "Every executive account, worst first. Failures = failed Entra ID sign-ins in 24h. MFA failed / blocked = right password but MFA failed, or blocked - treat as urgent. "
  "Several IPs or countries = someone else trying the account.",
  ["name","user","Value #A","Value #F","Value #B","Value #C","Value #D","Value #E"],
  {"name":"Name","user":"Account","Value #A":"Failures 24h","Value #F":"Last 15 min","Value #B":"MFA failed / blocked","Value #C":"Source IPs","Value #D":"Countries","Value #E":"Last failure"},
  ov=[col(c,[{"id":"decimals","value":0},{"id":"color","value":{"mode":"thresholds"}},{"id":"thresholds","value":{"mode":"absolute","steps":RED1}},ACC_BG,{"id":"custom.width","value":150}])
      for c in ("Failures 24h","Last 15 min","MFA failed / blocked")]+
     [col(c,[{"id":"decimals","value":0},{"id":"custom.width","value":110}]) for c in ("Source IPs","Countries")]+[WHENC("Last failure"),col("Name",[{"id":"custom.width","value":220}])],
  sort=[{"displayName":"Failures 24h","desc":True}],nov="Entra ID not connected yet - or the collector has not run since the exec section was added")
table("Executive team - recent failed sign-ins",[f'login_exec_recent_failure{{{L}}} * 1000'],0,22,14,9,
  "Newest 10 failures per executive account (Entra ID). Check the country and IP: unfamiliar ones mean someone else is trying the account.",
  ["Value","name","category","app","ip","country","reason"],
  {"Value":"When","name":"Name","category":"Type","app":"App","ip":"IP","country":"Country","reason":"Reason"},
  ov=[WHENC("When"),col("Type",[{"id":"custom.cellOptions","value":{"type":"color-text"}},{"id":"mappings","value":[{"type":"regex","options":{"pattern":"MFA failed|Blocked by.*|Locked out.*|External security.*","result":{"color":"red","index":0}}},{"type":"regex","options":{"pattern":".*","result":{"color":"text","index":1}}}]}])],
  sort=[{"displayName":"When","desc":True}],nov="No failed sign-ins for the executive team in 24h")
table("Executive team - AD failed logons (recent)",[f'addc_recent_failed_logons{{job="ad-dc",account=~"{EXEC_RE}"}}'],14,22,10,9,
  "Failed Windows logons for executive AD accounts seen by the domain controllers. Steady failures from one source = an old password saved on a device.",
  ["account","source_ip","dc","Value"],{"account":"Account","source_ip":"Source","dc":"DC","Value":"Failures"},
  sort=[{"displayName":"Failures","desc":True}],nov="No recent failed AD logons for the executive team")
_xt=next(p["id"] for p in P if p.get("title")=="Executive team - failed sign-ins (24h)")
for t in EXT: t["fieldConfig"]["defaults"]["links"]=[{"title":"Show executive team detail","url":VP(_xt),"oneClick":True}]
# highlight exec accounts wherever an account is listed further down
for p in P:
    if p.get("type")!="table" or p["title"].startswith("Executive team"): continue
    names=[v for k,v in p["transformations"][-1]["options"]["renameByName"].items() if k in ("user","account")]
    for nm in names: p["fieldConfig"]["overrides"].append(col(nm,[ACC_RED,ACC_BG]))
d={"title":"Failed logins","uid":"cabi-failed-logins","tags":["security","logins","cabi"],"timezone":"browser","editable":True,"schemaVersion":39,"version":1,
   "refresh":"5m","time":{"from":"now-24h","to":"now"},"graphTooltip":1,
   "links":[{"title":"SOC","type":"link","url":"/d/cabi-soc","icon":"dashboard"},{"title":"Security dashboards","type":"dashboards","tags":["security"],"asDropdown":True}],
   "templating":{"list":[]},"annotations":{"list":[]},"panels":P}
json.dump(d,open('failed-logins-dashboard.json','w'),indent=2); print(len(P),'panels')

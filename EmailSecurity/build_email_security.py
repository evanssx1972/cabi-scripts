import json
PROM={"type":"prometheus","uid":"PBFA97CFB590B2093"}
P=[]; n=[0]
def nid(): n[0]+=1; return n[0]
J='job="esg"'
def tile(name,expr,x,y,steps,desc,unit="short",dec=0,nov="0",maps=None):
    P.append({"id":nid(),"type":"stat","title":"","description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":4,"h":4},
      "targets":[{"refId":"A","datasource":PROM,"expr":expr,"instant":True,"legendFormat":name}],
      "fieldConfig":{"defaults":{"unit":unit,"decimals":dec,"noValue":nov,"mappings":maps or [],"color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":steps}},"overrides":[]},
      "options":{"colorMode":"background","graphMode":"none","textMode":"value_and_name","justifyMode":"center","text":{"titleSize":15,"valueSize":30},
        "reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
def table(title,targets,x,y,w,h,desc,order,rename,ov=(),sort=None,nov="Nothing in the last 24 hours"):
    P.append({"id":nid(),"type":"table","title":title,"description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":h},
      "targets":[{"refId":chr(65+i),"datasource":PROM,"expr":e,"instant":True,"format":"table"} for i,e in enumerate(targets)],
      "transformations":([{"id":"merge","options":{}}] if len(targets)>1 else [])+[{"id":"filterFieldsByName","options":{"include":{"names":order}}},
         {"id":"organize","options":{"renameByName":rename,"indexByName":{k:i for i,k in enumerate(order)}}}],
      "options":{"showHeader":True,"cellHeight":"sm","sortBy":sort or [],"footer":{"show":False}},
      "fieldConfig":{"defaults":{"custom":{"filterable":True,"align":"left"},"noValue":nov},"overrides":list(ov)}})
def col(name,props): return {"matcher":{"id":"byName","options":name},"properties":props}
BLUE=[{"color":"blue","value":None}]; GREEN=[{"color":"green","value":None}]
def amb(a,b): return [{"color":"green","value":None},{"color":"orange","value":a},{"color":"red","value":b}]
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":0,"w":24,"h":3},"options":{"mode":"markdown","content":
 "### Email security - Libraesva ESG (cabi.esvacloud.com)\nWhat the email gateway let through, blocked and rejected, the mail-flow rate, recent threats and who is being targeted. "
 "Figures cover the last 24 hours unless a tile says otherwise; refreshed every 15 minutes (read-only API user *grafana-api*).  [SOC](/d/cabi-soc) · [Failed logins](/d/cabi-failed-logins) · [Microsoft Security](/d/cabi-ms-security)"}})
I=f'esg_messages_24h{{{J},direction="incoming"'
tile("Inbound mail",f'sum({I}}})',0,3,BLUE,"All inbound messages processed by the gateway in the last 24 hours.")
tile("Delivered clean",f'sum({I},category="Delivered"}})',4,3,GREEN,"Inbound messages delivered (clean, welcomelisted, released).")
tile("Threats blocked",f'sum({I},category="Threat"}}) or vector(0)',8,3,amb(1,20),"Inbound viruses, phishing and sandbox (URLsand / QuickSand) detections blocked in 24 hours.")
tile("Spam blocked",f'sum({I},category="Spam"}}) or vector(0)',12,3,BLUE,"Inbound spam and blocklisted mail stopped in 24 hours.")
tile("Rejected at gateway",f'sum({I},category="Rejected at gateway"}}) or vector(0)',16,3,BLUE,"Connections refused before delivery: RBL (known-bad senders), unknown users, SPF/DMARC and other rejects.")
tile("Threats last hour",f'sum(esg_messages_1h{{{J},direction="incoming",category="Threat"}}) or vector(0)',20,3,amb(5,20),"Malicious emails blocked in the last hour - a jump means a campaign is under way.")
tile("Outbound mail",f'sum(esg_messages_24h{{{J},direction="outgoing"}})',0,7,BLUE,"Outbound messages sent through the gateway in 24 hours.")
tile("Received now",f'sum(esg_mta_rate{{{J},measure="received"}})',4,7,BLUE,"Messages received in the latest 10-minute sample (gateway MTA statistics).",dec=1)
tile("Bounced now",f'sum(esg_mta_rate{{{J},measure="bounced"}})',8,7,amb(5,20),"Messages bounced in the latest 10-minute sample.",dec=1)
tile("Release requests",f'max(esg_release_requests{{{J}}})',12,7,amb(1,10),"Users' requests to release mail from quarantine, waiting for an admin.")
tile("Licence days left",f'(max(esg_license_expiry_timestamp{{{J}}}) - time()) / 86400',16,7,[{"color":"red","value":None},{"color":"orange","value":30},{"color":"green","value":90}],"Days until the Libraesva ESG licence expires.")
tile("Data age",f'time() - max(esg_collector_last_run_timestamp{{{J}}})',20,7,[{"color":"green","value":None},{"color":"orange","value":1800},{"color":"red","value":3600}],"How long ago the collector last ran (every 15 minutes).",unit="s",nov="no data")
P.append({"id":nid(),"type":"timeseries","title":"Inbound mail per hour, by outcome","datasource":PROM,"gridPos":{"x":0,"y":11,"w":14,"h":9},
  "description":"Inbound messages in the previous hour, sampled every 15 minutes. Threat = virus, phishing, sandbox; Rejected = refused at the door (RBL, unknown user...).",
  "targets":[{"refId":"A","datasource":PROM,"expr":f'sum by (category) (esg_messages_1h{{{J},direction="incoming"}})',"legendFormat":"{{category}}"}],
  "fieldConfig":{"defaults":{"unit":"short","decimals":0,"min":0,"custom":{"fillOpacity":25,"lineWidth":1,"showPoints":"never","stacking":{"mode":"normal"}}},
    "overrides":[col("Threat",[{"id":"color","value":{"mode":"fixed","fixedColor":"red"}}]),col("Spam",[{"id":"color","value":{"mode":"fixed","fixedColor":"orange"}}]),
                 col("Delivered",[{"id":"color","value":{"mode":"fixed","fixedColor":"green"}}]),col("Rejected at gateway",[{"id":"color","value":{"mode":"fixed","fixedColor":"purple"}}])]},
  "options":{"legend":{"displayMode":"list","placement":"bottom"},"tooltip":{"mode":"multi","sort":"desc"}}})
P.append({"id":nid(),"type":"bargauge","title":"Inbound by result (24h)","datasource":PROM,"gridPos":{"x":14,"y":11,"w":10,"h":9},
  "description":"Every result the gateway gave inbound mail in the last 24 hours (as named in Libraesva).",
  "targets":[{"refId":"A","datasource":PROM,"expr":f'sort_desc(sum by (result) ({I}}}) > 0)',"instant":True,"legendFormat":"{{result}}"}],
  "fieldConfig":{"defaults":{"unit":"short","decimals":0,"min":0,"color":{"mode":"fixed","fixedColor":"blue"}},"overrides":[]},
  "options":{"orientation":"horizontal","displayMode":"basic","showUnfilled":True,"reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
table("Recent threats (24h)",[f'esg_recent_threat{{{J}}} * 1000'],0,20,24,10,
  "Newest malicious emails the gateway caught. Quarantined = held (can be released by an admin); no = rejected or deleted. Check whether the same sender or subject reached anyone else.",
  ["Value","result","sender","sender_ip","recipient","subject","quarantined"],
  {"Value":"Received","result":"Detection","sender":"Sender","sender_ip":"Sender IP","recipient":"Recipient","subject":"Subject","quarantined":"Quarantined"},
  ov=[col("Received",[{"id":"unit","value":"dateTimeAsLocal"},{"id":"custom.width","value":160}]),col("Detection",[{"id":"custom.width","value":140}])],sort=[{"displayName":"Received","desc":True}],nov="No threats in the last 24 hours")
R=lambda r: f'esg_report_value{{{J},report="{r}"}}'
table("Most-targeted recipients (24h)",[R("most-targeted-recipients")],0,30,8,10,"Mailboxes receiving the most blocked mail - candidates for extra awareness training or protection.",
  ["item","measure","Value"],{"item":"Recipient","measure":"Measure","Value":"Count"},sort=[{"displayName":"Count","desc":True}])
table("Top sender domains (24h)",[R("top-sender-domains-by-quantity")],8,30,8,10,"Domains sending us the most mail.",["item","measure","Value"],{"item":"Domain","measure":"Measure","Value":"Count"},sort=[{"displayName":"Count","desc":True}])
table("Spam rules hit most (24h)",[R("spam-rules-hits")],16,30,8,10,"Which anti-spam rules fired most - shows what kind of junk is arriving.",["item","measure","Value"],{"item":"Rule","measure":"Measure","Value":"Count"},sort=[{"displayName":"Count","desc":True}])
table("Top outbound mail relays (24h)",[R("top-mail-relays")],0,40,12,8,"Where outbound mail is delivered to most.",["item","measure","Value"],{"item":"Relay","measure":"Measure","Value":"Count"},sort=[{"displayName":"Count","desc":True}])
table("AI classifier (24h)",[R("ai-classifier-statistics")],12,40,12,8,"Libraesva's machine-learning classifier verdicts.",["section","item","measure","Value"],{"section":"Section","item":"Verdict","measure":"Measure","Value":"Count"},sort=[{"displayName":"Count","desc":True}])
P.append({"id":nid(),"type":"timeseries","title":"Mail-server flow (per 10-minute sample)","datasource":PROM,"gridPos":{"x":0,"y":48,"w":16,"h":8},
  "description":"Received, sent and bounced from the gateway's own MTA statistics (latest sample each collection). Bounces rising with sent flat = delivery problems.",
  "targets":[{"refId":"A","datasource":PROM,"expr":f'sum by (measure) (esg_mta_rate{{{J}}})',"legendFormat":"{{measure}}"}],
  "fieldConfig":{"defaults":{"unit":"short","min":0,"custom":{"fillOpacity":8,"lineWidth":2,"showPoints":"never"}},"overrides":[]},
  "options":{"legend":{"displayMode":"list","placement":"bottom"},"tooltip":{"mode":"multi"}}})
table("Collector - what it could read",[f'esg_section_ok{{{J}}}'],16,48,8,8,"Each part of the Libraesva API the collector reads. FAILED usually means the grafana-api user (or the user it acts as) lacks permission.",
  ["section","Value"],{"section":"Section","Value":"Status"},
  ov=[col("Status",[{"id":"custom.cellOptions","value":{"type":"color-text"}},{"id":"mappings","value":[{"type":"value","options":{"1":{"text":"OK","color":"green"},"0":{"text":"FAILED","color":"red"}}}]}])])
d={"title":"Email security (Libraesva)","uid":"cabi-email-security","tags":["security","email","cabi"],"timezone":"browser","editable":True,"schemaVersion":39,"version":1,
   "description":"Libraesva email gateway: mail flow, threats, spam, rejects, targeted users and licence.",
   "refresh":"5m","time":{"from":"now-24h","to":"now"},"graphTooltip":1,
   "links":[{"title":"SOC","type":"link","url":"/d/cabi-soc","icon":"dashboard"},{"title":"Security dashboards","type":"dashboards","tags":["security"],"asDropdown":True}],
   "templating":{"list":[]},"annotations":{"list":[]},"panels":P}
json.dump(d,open('email-security-dashboard.json','w'),indent=2); print(len(P),'panels')

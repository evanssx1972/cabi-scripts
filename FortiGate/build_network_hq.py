import json
PROM={"type":"prometheus","uid":"PBFA97CFB590B2093"}
J='job="fortigate", site=~"$site"'
P=[]; n=[0]
def nid(): n[0]+=1; return n[0]
def stat(title,expr,x,y,w,h,steps,desc,unit="none",dec=0,maps=None,graph="none",nov="-"):
    P.append({"id":nid(),"type":"stat","title":title,"description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":h},
      "targets":[{"refId":"A","datasource":PROM,"expr":expr,"instant":graph=="none","range":graph!="none"}],
      "fieldConfig":{"defaults":{"unit":unit,"decimals":dec,"noValue":nov,"mappings":maps or [],"color":{"mode":"thresholds"},"thresholds":{"mode":"absolute","steps":steps}},"overrides":[]},
      "options":{"colorMode":"background","graphMode":graph,"textMode":"value","justifyMode":"center","text":{"titleSize":13,"valueSize":30},
        "reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":False}}})
def ts(title,targets,x,y,w,h,desc,unit="bps",stack=False,minz=True):
    P.append({"id":nid(),"type":"timeseries","title":title,"description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":h},
      "targets":[{"refId":chr(65+i),"datasource":PROM,"expr":e,"legendFormat":l,"range":True} for i,(e,l) in enumerate(targets)],
      "fieldConfig":{"defaults":{"unit":unit,"min":0 if minz else None,"custom":{"fillOpacity":10,"lineWidth":2,"showPoints":"never","stacking":{"mode":"normal" if stack else "none"}}},"overrides":[]},
      "options":{"legend":{"displayMode":"table","placement":"right","calcs":["lastNotNull","max"]},"tooltip":{"mode":"multi","sort":"desc"}}})
def table(title,targets,x,y,w,h,desc,order,rename,ov=(),sort=None,nov="Nothing to show"):
    order=["site"]+[o for o in order if o!="site"]; rename=dict(rename,site="Site")
    P.append({"id":nid(),"type":"table","title":title,"description":desc,"datasource":PROM,"gridPos":{"x":x,"y":y,"w":w,"h":h},
      "targets":[{"refId":chr(65+i),"datasource":PROM,"expr":e,"instant":True,"format":"table"} for i,e in enumerate(targets)],
      "transformations":([{"id":"merge","options":{}}] if len(targets)>1 else [])+[
         {"id":"filterFieldsByName","options":{"include":{"names":order}}},
         {"id":"organize","options":{"renameByName":rename,"indexByName":{k:i for i,k in enumerate(order)}}}],
      "options":{"showHeader":True,"cellHeight":"sm","sortBy":sort or [],"footer":{"show":False}},
      "fieldConfig":{"defaults":{"custom":{"filterable":True,"align":"left"},"noValue":nov},"overrides":list(ov)}})
def col(name,props): return {"matcher":{"id":"byName","options":name},"properties":props}
OKMAP=lambda ok="OK",bad="DOWN":[{"type":"value","options":{"1":{"text":ok,"color":"green","index":0},"0":{"text":bad,"color":"red","index":1}}}]
CB={"id":"custom.cellOptions","value":{"type":"color-background","mode":"basic"}}
CT={"id":"custom.cellOptions","value":{"type":"color-text"}}
G=[{"color":"green","value":None}]
red1=[{"color":"green","value":None},{"color":"red","value":1}]
pct=[{"color":"green","value":None},{"color":"orange","value":70},{"color":"red","value":85}]
# ---------------- header
P.append({"id":nid(),"type":"text","title":"","gridPos":{"x":0,"y":0,"w":5,"h":8},"options":{"mode":"markdown","content":
 "## HQ network\n**FortiGate 400F HA pair** (CABI-Primary / CABI-Secondary) and the **10 FortiLink-managed FortiSwitches**.\n\n"
 "Read every 5 minutes from the FortiGate REST API (read-only). Traffic rates are 5-minute averages.\n\n"
 "[NOC](/d/cabi-noc) · [SOC](/d/cabi-soc) · [FortiAnalyzer](/d/cabi-fortianalyzer) · [WhatsUp Gold](/d/cabi-wug)"}})
stat("Firewall HA",f'min((((fortigate_ha_members{{{J}}} >= bool 2) * 2 + fortigate_ha_in_sync{{{J}}}) unless on (site) (max_over_time(fortigate_ha_members{{{J}}}[7d]) < 2)) or ((max_over_time(fortigate_ha_members{{{J}}}[7d]) < 2) * 0 + 3))',5,0,3,4,[{"color":"red","value":None},{"color":"orange","value":2},{"color":"green","value":3}],
     "Each HA pair has both units and their configuration in sync (stand-alone FortiGates count as OK).",maps=[{"type":"value","options":{"3":{"text":"OK - in sync","index":0},"2":{"text":"OUT OF SYNC","index":1},"1":{"text":"ONE UNIT","index":2},"0":{"text":"ONE UNIT","index":3}}}])
stat("Firewall CPU",f'max(fortigate_cpu_percent{{{J}}})',8,0,2,4,pct,"FortiGate CPU (1-minute) - busiest site shown.",unit="percent")
stat("Firewall memory",f'max(fortigate_memory_percent{{{J}}})',10,0,2,4,[{"color":"green","value":None},{"color":"orange","value":75},{"color":"red","value":85}],"FortiGate memory - highest site shown. Conserve mode starts at about 88%.",unit="percent")
stat("Sessions",f'max(fortigate_sessions{{{J}}})',12,0,2,4,G,"Current firewall sessions.",unit="short",graph="area")
stat("Internet",f'min(fortigate_interface_up{{{J}}} and on (site, interface) group by (site, interface) (max_over_time(fortigate_default_route{{{J}}}[7d])))',14,0,3,4,[{"color":"red","value":None},{"color":"green","value":1}],
     "Internet (default-route) links up - worst site shown.",maps=OKMAP("UP","DOWN"))
stat("Site VPNs up",f'sum(fortigate_ipsec_tunnel_up{{{J}}}) / count(fortigate_ipsec_tunnel_up{{{J}}})',17,0,2,4,[{"color":"red","value":None},{"color":"orange","value":0.5},{"color":"green","value":1}],
     "Site-to-site IPsec tunnels up (Silwood, Azure, iOmart NSX).",unit="percentunit")
stat("Remote VPN users",f'sum(fortigate_ipsec_dialup_connected{{{J}}}) or vector(0)',19,0,2,4,G,"Dial-up IPsec (remote user) tunnels connected now.",graph="area")
stat("Data age",f'time() - max(fortigate_collector_last_run_timestamp{{{J}}})',21,0,3,4,[{"color":"green","value":None},{"color":"orange","value":900},{"color":"red","value":1800}],
     "How long ago the collector last ran (every 5 minutes).",unit="s",nov="no data")
stat("Switches online",f'sum(fortigate_switch_up{{{J}}})',5,4,3,4,G,"FortiSwitches connected and authorised over FortiLink.")
stat("Switches offline",f'count(fortigate_switch_up{{{J}}} == 0) or vector(0)',8,4,2,4,red1,"FortiSwitches not connected.")
stat("Uplinks down",f'count(fortigate_switch_port_up{{{J}}} == 0 and on (site, switch, port) max by (site, switch, port) (max_over_time(fortigate_switch_port_up{{{J}, role!="access"}}[7d])) == 1) or vector(0)',10,4,2,4,red1,
     "Switch uplinks / FortiLink / MCLAG links that are down (were up in the last 7 days).")
stat("Switch hardware faults",f'(count(fortigate_switch_psu_ok{{{J}}} == 0) or vector(0)) + (count(fortigate_switch_fan_ok{{{J}}} == 0) or vector(0)) + (count(fortigate_switch_health_ok{{{J}}} == 0) or vector(0))',12,4,2,4,red1,
     "Failed PSUs + failed fans + switches whose overall health is not good.")
stat("Ports down (were up)",f'count(fortigate_switch_port_up{{{J}}} == 0 and on (site, switch, port) max by (site, switch, port) (max_over_time(fortigate_switch_port_up{{{J}}}[7d])) == 1) or vector(0)',14,4,3,4,
     [{"color":"green","value":None},{"color":"orange","value":1}],"Switch ports that were up in the last 7 days and are down now (see the table below).")
stat("Ports with errors (24h)",f'count((increase(fortigate_switch_port_rx_errors_total{{{J}}}[24h]) + increase(fortigate_switch_port_crc_alignments_total{{{J}}}[24h])) > 0) or vector(0)',17,4,2,4,
     [{"color":"green","value":None},{"color":"orange","value":1}],"Switch ports with receive/CRC errors in the last 24 hours.")
stat("Switches past end of support",f'count(fortigate_switch_end_of_support_timestamp{{{J}}} < time()) or vector(0)',19,4,2,4,red1,
     "FortiSwitches past Fortinet end-of-support (no more firmware or security fixes).")
stat("Default route",f'max(fortigate_default_routes{{{J}}})',21,4,3,4,[{"color":"red","value":None},{"color":"green","value":1}],
     "Default routes installed on the FortiGate (0 = no internet).",maps=[{"type":"value","options":{"0":{"text":"NONE","index":0}}}])
# ---------------- traffic
ts("Internet traffic",[(f'sum by (site) (rate(fortigate_interface_rx_bytes_total{{{J}}}[10m]) and on (site, interface) group by (site, interface) (max_over_time(fortigate_default_route{{{J}}}[7d]))) * 8',"{{site}} in (download)"),
    (f'sum by (site) (rate(fortigate_interface_tx_bytes_total{{{J}}}[10m]) and on (site, interface) group by (site, interface) (max_over_time(fortigate_default_route{{{J}}}[7d]))) * 8',"{{site}} out (upload)")],0,8,12,8,"Internet link throughput per site (interfaces with a default route).")
ts("Firewall load",[(f'max by (site) (fortigate_cpu_percent{{{J}}})',"{{site}} CPU %"),(f'max by (site) (fortigate_memory_percent{{{J}}})',"{{site}} memory %")],12,8,6,8,"FortiGate CPU and memory.",unit="percent")
ts("Site VPN traffic",[(f'rate(fortigate_ipsec_rx_bytes_total{{{J}}}[10m]) * 8 + rate(fortigate_ipsec_tx_bytes_total{{{J}}}[10m]) * 8',"{{site}} {{tunnel}}")],18,8,6,8,"In + out per site-to-site tunnel.")
# ---------------- switches
table("Switches",[f'fortigate_switch_up{{{J}}}',f'max by (site, switch) (fortigate_switch_health_ok{{{J}}})',f'max by (site, switch) (fortigate_switch_cpu_percent{{{J}}})',
    f'max by (site, switch) (fortigate_switch_memory_percent{{{J}}})',f'max by (site, switch) (fortigate_switch_temperature_celsius{{{J}}})',f'min by (site, switch) (fortigate_switch_psu_ok{{{J}}})',
    f'min by (site, switch) (fortigate_switch_fan_ok{{{J}}})',f'count by (site, switch) (fortigate_switch_port_up{{{J}}} == 1)',f'max by (site, switch) (fortigate_switch_uptime_seconds{{{J}}})',
    f'max by (site, switch) ((fortigate_switch_end_of_support_timestamp{{{J}}} - time()) / 86400)'],0,16,24,9,
    "Every FortiLink switch. End of support = days until Fortinet stops firmware/security fixes for that model (red = already ended).",
    ["switch","Value #A","Value #B","model","firmware","ip","Value #H","Value #C","Value #D","Value #E","Value #F","Value #G","Value #I","Value #J"],
    {"switch":"Switch","Value #A":"FortiLink","Value #B":"Health","model":"Model","firmware":"Firmware","ip":"IP","Value #H":"Ports up","Value #C":"CPU","Value #D":"Memory",
     "Value #E":"Temp","Value #F":"PSUs","Value #G":"Fans","Value #I":"Uptime","Value #J":"End of support (days)"},
    ov=[col("FortiLink",[CB,{"id":"mappings","value":OKMAP("Connected","OFFLINE")},{"id":"custom.width","value":100}]),
        col("Health",[CB,{"id":"mappings","value":OKMAP("Good","CHECK")},{"id":"custom.width","value":80}]),
        col("PSUs",[CT,{"id":"mappings","value":OKMAP("OK","FAILED")},{"id":"custom.width","value":70}]),
        col("Fans",[CT,{"id":"mappings","value":OKMAP("OK","FAILED")},{"id":"custom.width","value":70}]),
        col("CPU",[{"id":"unit","value":"percent"}]),col("Memory",[{"id":"unit","value":"percent"}]),col("Temp",[{"id":"unit","value":"celsius"},{"id":"decimals","value":0}]),
        col("Uptime",[{"id":"unit","value":"dtdurations"},{"id":"decimals","value":0}]),
        col("End of support (days)",[CT,{"id":"decimals","value":0},{"id":"thresholds","value":{"mode":"absolute","steps":[{"color":"red","value":None},{"color":"orange","value":0},{"color":"green","value":365}]}},
            {"id":"mappings","value":[{"type":"range","options":{"from":-100000,"to":0,"result":{"text":"ENDED","color":"red","index":0}}}]},{"id":"noValue","value":"not announced"}])],
    sort=[{"displayName":"Switch","desc":False}])
table("Uplinks, FortiLink and MCLAG links",[f'max by (site, switch, port, role, peer) (last_over_time(fortigate_switch_port_up{{{J}, role!="access"}}[7d]))',
    f'max by (site, switch, port) (fortigate_switch_port_up{{{J}}})',f'max by (site, switch, port) (fortigate_switch_port_speed_mbps{{{J}}})',
    f'max by (site, switch, port) (rate(fortigate_switch_port_rx_bytes_total{{{J}}}[10m]) * 8 + rate(fortigate_switch_port_tx_bytes_total{{{J}}}[10m]) * 8)'],0,25,12,10,
    "Inter-switch and FortiGate links (redundant pairs). A down link here means lost redundancy.",
    ["switch","port","peer","role","Value #B","Value #C","Value #D"],{"switch":"Switch","port":"Port","peer":"Connects to","role":"Type","Value #B":"Status","Value #C":"Speed","Value #D":"Traffic"},
    ov=[col("Status",[CB,{"id":"mappings","value":OKMAP("Up","DOWN")},{"id":"custom.width","value":70}]),col("Speed",[{"id":"unit","value":"Mbits"}]),col("Traffic",[{"id":"unit","value":"bps"}])],
    sort=[{"displayName":"Status","desc":False}])
table("Ports down that were up (last 7 days)",[f'fortigate_switch_port_up{{{J}}} == 0 and on (site, switch, port) max by (site, switch, port) (max_over_time(fortigate_switch_port_up{{{J}}}[7d])) == 1'],12,25,12,10,
    "Something unplugged, powered off or failed. Core-switch ports are servers, ESXi hosts and storage.",
    ["switch","port","vlan","role"],{"switch":"Switch","port":"Port","vlan":"VLAN","role":"Type"},sort=[{"displayName":"Switch","desc":False}],nov="No ports have gone down")
ts("Busiest switch ports",[(f'topk(10, rate(fortigate_switch_port_rx_bytes_total{{{J}}}[10m]) * 8 + rate(fortigate_switch_port_tx_bytes_total{{{J}}}[10m]) * 8)',"{{site}} {{switch}} {{port}}")],0,35,12,9,
   "Top 10 switch ports by in + out throughput.")
table("Port errors and drops (24h)",[f'(increase(fortigate_switch_port_rx_errors_total{{{J}}}[24h]) + increase(fortigate_switch_port_tx_errors_total{{{J}}}[24h]) + increase(fortigate_switch_port_crc_alignments_total{{{J}}}[24h])) > 0',
    f'(increase(fortigate_switch_port_rx_drops_total{{{J}}}[24h]) + increase(fortigate_switch_port_tx_drops_total{{{J}}}[24h])) > 1000'],12,35,12,9,
    "Errors (incl. CRC) usually mean a bad cable/optic. Drops usually mean congestion (bursts bigger than the port buffer).",
    ["switch","port","Value #A","Value #B"],{"switch":"Switch","port":"Port","Value #A":"Errors","Value #B":"Drops"},
    ov=[col("Errors",[CT,{"id":"decimals","value":0},{"id":"thresholds","value":{"mode":"absolute","steps":[{"color":"text","value":None},{"color":"orange","value":1},{"color":"red","value":1000}]}}]),
        col("Drops",[{"id":"decimals","value":0},{"id":"unit","value":"short"}])],sort=[{"displayName":"Errors","desc":True}],nov="No errors")
# ---------------- FortiGate interfaces / routing / VPN
table("FortiGate interfaces and VLANs",[f'fortigate_interface_up{{{J}}} and on (site, interface) max by (site, interface) (max_over_time(fortigate_interface_up{{{J}}}[7d])) == 1',
    f'max by (site, interface) (fortigate_interface_speed_mbps{{{J}}})',
    f'max by (site, interface) (rate(fortigate_interface_rx_bytes_total{{{J}}}[10m]) * 8)',f'max by (site, interface) (rate(fortigate_interface_tx_bytes_total{{{J}}}[10m]) * 8)',
    f'max by (site, interface) (increase(fortigate_interface_rx_errors_total{{{J}}}[24h]) + increase(fortigate_interface_tx_errors_total{{{J}}}[24h]))'],0,44,14,12,
    "FortiGate physical links, VLANs and Wi-Fi SSIDs (ports not used in the last 7 days hidden). In/out are from the FortiGate's point of view.",
    ["interface","alias","ip","Value #A","Value #B","Value #C","Value #D","Value #E"],
    {"interface":"Interface","alias":"Description","ip":"Gateway IP","Value #A":"Link","Value #B":"Speed","Value #C":"In","Value #D":"Out","Value #E":"Errors 24h"},
    ov=[col("Link",[CB,{"id":"mappings","value":OKMAP("Up","DOWN")},{"id":"custom.width","value":65}]),col("Speed",[{"id":"unit","value":"Mbits"}]),
        col("In",[{"id":"unit","value":"bps"}]),col("Out",[{"id":"unit","value":"bps"}]),col("Errors 24h",[{"id":"decimals","value":0}])],
    sort=[{"displayName":"In","desc":True}])
table("Site-to-site VPNs",[f'fortigate_ipsec_tunnel_up{{{J}}}',f'max by (site, tunnel) (rate(fortigate_ipsec_rx_bytes_total{{{J}}}[10m]) * 8)',f'max by (site, tunnel) (rate(fortigate_ipsec_tx_bytes_total{{{J}}}[10m]) * 8)'],14,44,10,6,
    "IPsec tunnels to other sites / clouds.",["tunnel","remote","Value #A","Value #B","Value #C"],
    {"tunnel":"Tunnel","remote":"Remote gateway","Value #A":"Status","Value #B":"In","Value #C":"Out"},
    ov=[col("Status",[CB,{"id":"mappings","value":OKMAP("Up","DOWN")},{"id":"custom.width","value":70}]),col("In",[{"id":"unit","value":"bps"}]),col("Out",[{"id":"unit","value":"bps"}])])
table("Routing",[f'fortigate_default_route{{{J}}}',f'sum(fortigate_routes{{{J}}})'],14,50,10,6,
    "Default route(s) to the internet per site. Full table: Network > Static Routes / Routing Monitor.",
    ["interface","gateway","Value #A"],{"interface":"Default route via","gateway":"Gateway","Value #A":"Distance"})
table("Optics with faults",[f'fortigate_switch_transceiver_ok{{{J}}} == 0'],0,56,12,6,"SFP/QSFP modules reporting a fault.",
    ["switch","port","type","part"],{"switch":"Switch","port":"Port","type":"Type","part":"Part number"},nov="All optics OK")
ts("Remote-user VPN connections",[(f'sum(fortigate_ipsec_dialup_connected{{{J}}}) or vector(0)',"Connected")],12,56,12,6,"Dial-up IPsec tunnels (remote users).",unit="short")
d={"title":"Network - FortiGates & FortiSwitches","uid":"cabi-network-hq","tags":["network","fortigate","cabi"],"timezone":"browser","editable":True,"schemaVersion":39,"version":1,
   "refresh":"1m","time":{"from":"now-24h","to":"now"},"graphTooltip":1,
   "links":[{"title":"NOC","type":"link","url":"/d/cabi-noc","icon":"dashboard"}],"templating":{"list":[{"name":"site","label":"Site","type":"query","datasource":PROM,"query":{"query":"label_values(fortigate_up{job=\"fortigate\"}, site)","refId":"site"},"definition":"label_values(fortigate_up{job=\"fortigate\"}, site)","refresh":2,"includeAll":True,"multi":True,"allValue":".*","current":{"selected":True,"text":["All"],"value":["$__all"]},"sort":1}]},"annotations":{"list":[]},"panels":P}
json.dump(d,open('network-hq-dashboard.json','w'),indent=2); print(len(P),'panels')
import subprocess; subprocess.run(['python3','relayout_network_hq.py','network-hq-dashboard.json']); subprocess.run(['python3','link_tiles_network_hq.py','network-hq-dashboard.json'])

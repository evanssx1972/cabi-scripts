import json, sys
f = sys.argv[1] if len(sys.argv) > 1 else 'network-hq-dashboard.json'
d = json.load(open(f)); P = d['panels']
SHORT = {"Firewall HA":"Firewall HA","Firewall CPU":"Firewall CPU","Firewall memory":"Firewall memory","Sessions":"Sessions",
 "Site VPNs up":"Site VPNs up","Remote VPN users":"Remote VPN users","Data age":"Data age",
 "Switches online":"Switches online","Switches offline":"Switches offline","Uplinks down":"Uplinks down","Switch hardware faults":"Switch HW faults",
 "Ports down (were up)":"Ports down","Ports with errors (24h)":"Ports with errors","Switches past end of support":"Past end of support","Default route":"Default route"}
if any(p['type'] == 'stat' and p['title'] == '' for p in P): raise SystemExit('already done')
stats = [p for p in P if p['type'] == 'stat']
for i, p in enumerate(stats):
    p['gridPos'] = {'x': (i % 8) * 3, 'y': 3 + (i // 8) * 4, 'w': 3, 'h': 4}
    p['targets'][0]['legendFormat'] = SHORT.get(p['title'], p['title']); p['title'] = ''
    p['options']['textMode'] = 'value_and_name'; p['options']['text'] = {'titleSize': 15, 'valueSize': 30}
hdr = P[0]; hdr['gridPos'] = {'x': 0, 'y': 0, 'w': 24, 'h': 3}
hdr['options']['content'] = ("### Network - FortiGates & FortiSwitches (HQ, Silwood) - pick sites at the top\n"
 "Read every 5 minutes from the FortiGate REST API (read-only); traffic rates are 5-minute averages. Hover a tile's (i) for what it counts.  "
 "[NOC](/d/cabi-noc) · [SOC](/d/cabi-soc) · [FortiAnalyzer](/d/cabi-fortianalyzer) · [WhatsUp Gold](/d/cabi-wug)")
for p in P:
    if p['type'] != 'stat' and p is not hdr: p['gridPos']['y'] += 3
json.dump(d, open(f, 'w'), indent=2); print('layout updated')

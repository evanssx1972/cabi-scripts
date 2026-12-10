import json, sys
# Makes each tile on the network dashboard open the panel that explains it (full screen, same sites and time range).
f = sys.argv[1] if len(sys.argv) > 1 else 'network-hq-dashboard.json'
d = json.load(open(f)); P = d['panels']
by_title = {p['title']: p['id'] for p in P if p.get('title')}
TARGET = {"Firewall HA": "Firewall load", "Firewall CPU": "Firewall load", "Firewall memory": "Firewall load", "Sessions": "Firewall load",
 "Internet": "Internet traffic", "Site VPNs up": "Site-to-site VPNs", "Remote VPN users": "Remote-user VPN connections",
 "Switches online": "Switches", "Switches offline": "Switches", "Switch HW faults": "Switches", "Past end of support": "Switches",
 "Uplinks down": "Uplinks, FortiLink and MCLAG links", "Ports down": "Ports down that were up (last 7 days)",
 "Ports with errors": "Port errors and drops (24h)", "Default route": "Routing"}
n = 0
for p in P:
    if p['type'] != 'stat': continue
    name = p['targets'][0].get('legendFormat', '')
    if name == 'Data age':
        url, title = '/d/cabi-noc', 'Open NOC (monitoring feeds)'
    elif TARGET.get(name) in by_title:
        url, title = f"/d/{d['uid']}?${{__url_time_range}}&${{site:queryparam}}&viewPanel={by_title[TARGET[name]]}", f'Show {TARGET[name]}'
    else: continue
    p['fieldConfig']['defaults']['links'] = [{'title': title, 'url': url, 'oneClick': True}]; n += 1
json.dump(d, open(f, 'w'), indent=2); print(n, 'tiles linked')

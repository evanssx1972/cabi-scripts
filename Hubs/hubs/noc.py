import json
"""NOC hub - infrastructure operations. Audience: infrastructure team (folder '2. NOC')."""
from cabi_dash import Hub, Section, tile, table, chart, steps, LO, HI, GREEN, AMBER, RED

HUB = Hub("cabi-hub-noc", "NOC - infrastructure operations", folder="2. NOC", time="now-24h", refresh="1m", tags=["noc", "infrastructure"],
          description="Infrastructure operations hub: live status first, then one tab per area. Built by publish_hubs.py - do not edit in Grafana.")
HUB.annotate("firewall", "meraki", "reboots", "critical")
ov = HUB.tab_from("Overview", "cabi-noc", names={"cabi-noc": "NOC"})

# ---- one status tile per hub tab (from alert_areas.py), replacing the old 11 broad area tiles
import alert_areas as AA
_SEVMAP = [{"type": "value", "options": {"0": {"text": "OK", "color": "green", "index": 0}, "1": {"text": "WARNING", "color": "orange", "index": 1},
                                         "2": {"text": "CRITICAL", "color": "red", "index": 2}}}]
for _sec in ov.sections:
    _sec.panels = [p for p in _sec.panels if "cabi:noc_alerts:severity{area=" not in json.dumps(p.get("targets", []))]
    for p in _sec.panels:                     # "Firing now" table: Area column shows the tab, same patterns as the rule
        if p.get("title") == "Firing now":
            amap = []
            for i, (_, name, _, _, pats) in enumerate(reversed(AA.TABS)):
                for lab, rx in pats:
                    if lab == "alertname": amap.append({"type": "regex", "options": {"pattern": f"^{rx}$", "result": {"text": name, "index": len(amap)}}})
            for o in p.get("fieldConfig", {}).get("overrides", []):
                if o.get("matcher", {}).get("options") == "Area":
                    o["properties"] = [x for x in o["properties"] if x.get("id") != "mappings"] + [{"id": "mappings", "value": amap}]
_status = []
for g, gtitle in AA.GROUPS:
    tiles = [tile(name, f'max(cabi:noc_alerts:severity{{tab="{name}"}}) or vector(0)', steps(None, GREEN, 1, AMBER, 2, RED),
                  f"Worst firing alert for {name}. Click to open its tab.", AA.tab_link(hub, tabname), mappings=_SEVMAP)
             for gg, name, hub, tabname, _ in AA.TABS if gg == g]
    if tiles: _status.append(Section(f"Status - {gtitle}", tiles))
# headline tiles first, then the status tiles, then "Firing now" and the 24h panels (they used to push the status tiles off screen)
_head = ov.sections[0] if ov.sections else Section("NOC", [])
_tiles = [p for p in _head.panels if p.get("type") in ("stat", "gauge")]
_rest = [p for p in _head.panels if p.get("type") not in ("stat", "gauge")
         and not (p.get("type") == "text" and "CABI IT Operations - NOC" in json.dumps(p.get("options", {})))]
for p in _tiles:                              # the Infinity "Acknowledged" tile showed its field name ("state")
    if (p.get("datasource") or {}).get("type", "").startswith("yesoreyeram"):
        p.setdefault("fieldConfig", {}).setdefault("defaults", {})["displayName"] = "Acknowledged"
ov.sections[0:1] = [Section("NOC - right now", _tiles)] + _status + ([Section("Firing now and last 24 hours", _rest)] if _rest else [])
HUB.tab_from("Alerts", "cabi-alerts", names={"cabi-alerts": "Alerts"})
HUB.tab_from("Servers", "cabi-windows", "ServerUpdates", "cabi-linux",
             names={"cabi-windows": "Windows", "ServerUpdates": "Server updates", "cabi-linux": "MarkLogic"})
HUB.tab_from("Active Directory", "cabi-ad-map", "ad-domain-controllers", names={"cabi-ad-map": "Map", "ad-domain-controllers": "Domain controllers"})
net = HUB.tab_from("Network", "cabi-network-map", "cabi-network-hq", "cabi-wug",
                   names={"cabi-network-map": "Map", "cabi-network-hq": "FortiGates and FortiSwitches", "cabi-wug": "WhatsUp Gold"})

# ---- Sites and VPN (Cisco Meraki) - native panels from the meraki collector (job="meraki"), placed after the network map
def _col(name, *props): return {"matcher": {"id": "byName", "options": name}, "properties": list(props)}
_UPDOWN = [{"id": "mappings", "value": [{"type": "value", "options": {"1": {"text": "Up", "color": "green", "index": 0},
                                                                    "0": {"text": "DOWN", "color": "red", "index": 1}}}]},
           {"id": "custom.cellOptions", "value": {"type": "color-background"}}, {"id": "custom.width", "value": 90}]
_RATE = lambda a, r: [{"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, GREEN, a, AMBER, r, RED)}},
                      {"id": "color", "value": {"mode": "thresholds"}}, {"id": "custom.cellOptions", "value": {"type": "color-text"}}]
MERAKI = [
    Section("Sites and VPN (Meraki) - status", [
        tile("Site MXs offline", 'count(meraki_device_up{product="appliance"} == 0) or vector(0)', LO(1, 1),
             "Meraki MX firewalls at the sites that the Meraki cloud sees as offline."),
        tile("VPN peers down", 'count(max by (peer_network) (meraki_vpn_peer_reachable{type="meraki"}) == 0) or vector(0)', LO(1, 1),
             "Sites whose Meraki AutoVPN can't be reached from any other site (normally the HQ hub)."),
        tile("Third-party VPNs down", 'count(meraki_vpn_peer_reachable{type="thirdparty"} == 0) or vector(0)', LO(1, 1),
             "Non-Meraki VPN peers (e.g. Azure, partners) configured on the Meraki MXs that are unreachable."),
        tile("WAN uplinks failed", 'count(meraki_uplink_up == 0) or vector(0)', LO(1, 1),
             "MX internet uplinks reporting failed or not connected (a site on its backup line, or a second line that's down)."),
        tile("Uplinks with packet loss", 'count(meraki_uplink_loss_percent > 2) or vector(0)', LO(1, 1),
             "Uplinks losing more than 2% of pings to the internet over the last 5 minutes."),
        tile("Collector age", '(time() - max(meraki_collector_last_run_timestamp)) / 60', LO(15, 30),
             "Minutes since the Meraki collector last ran (runs every 5 minutes).", unit="m", novalue="not installed")]),
    Section("Sites and VPN (Meraki) - per site", [
        table("Site firewalls (MX)", ['meraki_device_up{product="appliance"}', 'max by (network) (meraki_vpn_mode)'],
              [("network", "Site"), ("name", "MX"), ("model", "Model"), ("status", "Status"), ("Value #A", "Up"), ("mode", "VPN role"),
               ("public_ip", "Public IP")],
              "Every Meraki MX, from the Meraki dashboard. Status: online / alerting / offline / dormant.",
              sort=[{"displayName": "Up", "desc": False}], overrides=[_col("Up", *_UPDOWN)]),
        table("VPN between sites", ['meraki_vpn_peer_reachable{type="meraki"}', "meraki_vpn_peer_latency_ms", "meraki_vpn_peer_loss_percent",
                                    "meraki_vpn_peer_jitter_ms"],
              [("network", "From"), ("peer_network", "To"), ("Value #A", "Reachable"), ("Value #B", "Latency"), ("Value #C", "Loss"), ("Value #D", "Jitter")],
              "Meraki AutoVPN tunnels as each MX sees them. Latency, loss and jitter are 15-minute averages.",
              sort=[{"displayName": "Reachable", "desc": False}],
              overrides=[_col("Reachable", *_UPDOWN), _col("Latency", {"id": "unit", "value": "ms"}, *_RATE(200, 400)),
                         _col("Loss", {"id": "unit", "value": "percent"}, {"id": "decimals", "value": 1}, *_RATE(1, 5)),
                         _col("Jitter", {"id": "unit", "value": "ms"}, *_RATE(20, 50))]),
        table("WAN uplinks", ["meraki_uplink_up", "meraki_uplink_loss_percent", "meraki_uplink_latency_ms", "meraki_uplink_in_bps", "meraki_uplink_out_bps"],
              [("network", "Site"), ("interface", "Uplink"), ("status", "Status"), ("Value #A", "Up"), ("Value #B", "Loss"), ("Value #C", "Latency"),
               ("Value #D", "In (1h avg)"), ("Value #E", "Out (1h avg)"), ("public_ip", "Public IP")],
              "Each MX internet line. Loss and latency are to the internet (Meraki pings 8.8.8.8), last 5 minutes. "
              "Status 'ready' = a healthy standby line.",
              sort=[{"displayName": "Up", "desc": False}],
              overrides=[_col("Up", *_UPDOWN), _col("Loss", {"id": "unit", "value": "percent"}, {"id": "decimals", "value": 1}, *_RATE(1, 5)),
                         _col("Latency", {"id": "unit", "value": "ms"}, *_RATE(150, 300)),
                         _col("In (1h avg)", {"id": "unit", "value": "bps"}), _col("Out (1h avg)", {"id": "unit", "value": "bps"})]),
        table("Third-party VPN peers", ['meraki_vpn_peer_reachable{type="thirdparty"}'],
              [("network", "Meraki site"), ("peer_network", "Peer"), ("peer_ip", "Peer IP"), ("Value", "Reachable")],
              "Non-Meraki IPsec peers configured on the Meraki MXs.", overrides=[_col("Reachable", *_UPDOWN)])]),
    Section("Sites and VPN (Meraki) - trends", [
        chart("VPN latency to each site", [("max by (peer_network) (meraki_vpn_peer_latency_ms)", "{{peer_network}}")],
              "Meraki AutoVPN latency to each site (15-minute averages).", unit="ms"),
        chart("VPN packet loss", [("max by (peer_network) (meraki_vpn_peer_loss_percent)", "{{peer_network}}")],
              "Meraki AutoVPN packet loss to each site.", unit="percent"),
        chart("Internet traffic per site", [("sum by (network) (meraki_uplink_in_bps)", "{{network}} in"),
                                             ("-sum by (network) (meraki_uplink_out_bps)", "{{network}} out")],
              "Each site's internet traffic (hourly average; out is shown below the line).", unit="bps", lo=None)]),
]
_at = next((i for i, x in enumerate(net.sections) if not x.title.startswith("Map")), len(net.sections))
net.sections[_at:_at] = MERAKI
HUB.tab_from("Backups", "cabi-backup-map", "cabi-backups", names={"cabi-backup-map": "Map", "cabi-backups": "Backups"})
HUB.tab_from("Virtualisation", "cabi-vmware", "cabi-vmware-map", "cabi-iomart-vcd", "cabi-iomart-map",
             names={"cabi-vmware": "VMware", "cabi-vmware-map": "VMware map", "cabi-iomart-vcd": "iOmart", "cabi-iomart-map": "iOmart map"})
HUB.tab_from("Uptime", "cabi-uptimerobot-ops", names={"cabi-uptimerobot-ops": "Operations uptime"})
HUB.tab_from("Monitoring", "cabi-grafana-usage", names={"cabi-grafana-usage": "Grafana usage"})


# ---- Exchange (on-prem HQ-EX001 / HQ-EX1): windows_exporter 'exchange' collector + cabi-exchange-textfile.ps1 (every 15 min)
_BG = lambda m: [{"id": "mappings", "value": [{"type": "value", "options": {k: {"text": t, "color": c, "index": i}}} for i, (k, t, c) in enumerate(m)]},
                 {"id": "custom.cellOptions", "value": {"type": "color-background"}}]
EXI = 'instance=~"(?i)hq-ex001|hq-ex1"'
_mb = lambda n, unit="decbytes": _col(n, {"id": "unit", "value": unit})
ex = HUB.tab("Exchange")
HUB.tabs.remove(ex); HUB.tabs.insert(next(i for i, t in enumerate(HUB.tabs) if t.title == "Servers") + 1, ex)
ex.section("Exchange - right now",
    tile("Servers up", f'count(up{{job="windows",{EXI}}} == 1) or vector(0)', steps(None, RED, 1, AMBER, 2, GREEN),
         "Exchange servers Prometheus can reach (windows_exporter). Expect 2."),
    tile("Databases dismounted", "count(cabi_exchange_db_mounted == 0) or vector(0)", LO(1, 1),
         "Mailbox databases that are not mounted - users on them have no mail. Mount it (Exchange admin centre > servers > databases)."),
    tile("DB copies unhealthy", "count(cabi_exchange_db_copy_healthy == 0) or vector(0)", LO(1, 1),
         "Database copies (DAG) that are not Healthy / Mounted - failed, suspended or resynchronising. Resilience is reduced until fixed."),
    tile("Mail queued", 'sum(cabi_exchange_queue_messages{type!~"(?i)shadow.*"}) or vector(0)', LO(50, 200),
         "Messages waiting in the transport queues (shadow copies excluded). A steady rise means mail is not leaving - check the queue table below."),
    tile("Poison / unreachable", 'sum(cabi_exchange_queue_messages{queue=~"(?i).*(poison|unreachable)$"}) or vector(0)', LO(1, 1),
         "Messages Exchange cannot deliver at all (no route, or a message that crashes transport). Needs someone to look in Queue Viewer."),
    tile("Exchange services stopped", f'count(windows_service_state{{{EXI},name=~"(?i)msexchange.*|hostcontrollerservice",state="stopped"}} == 1) or vector(0)', LO(1, 1),
         "Core Exchange services that are stopped (POP3/IMAP not counted)."),
    tile("Health sets unhealthy", "count(cabi_exchange_health == 0) or vector(0)", LO(1, 3),
         "Exchange Managed Availability health sets reporting Unhealthy (Get-HealthReport). Exchange often fixes these itself - a persistent one needs a look."),
    tile("In maintenance mode", 'count(cabi_exchange_component_active{component="ServerWideOffline"} == 0) or vector(0)', LO(1, 1),
         "Servers set to maintenance mode (ServerWideOffline inactive) - e.g. left that way after patching."),
    tile("Certificate days left", '(min(cabi_exchange_cert_expiry_timestamp{services!~"None|"}) - time()) / 86400', HI(30, 14),
         "Days until the first Exchange certificate in use (IIS / SMTP) expires. OWA, Outlook and mail flow break when it does.", novalue="-"),
    tile("Version supported", "min(cabi_exchange_supported)", steps(None, RED, 1, GREEN),
         "Exchange 2016 and 2019 left Microsoft support on 14 Oct 2025 (no more security updates). Exchange Server Subscription Edition (SE) is supported.",
         novalue="-", mappings=[{"type": "value", "options": {"1": {"text": "Yes (SE)"}, "0": {"text": "OUT OF SUPPORT"}}}]),
    tile("Outlook users", f"sum(windows_exchange_mapihttp_emsmdb_active_user_count{{{EXI}}})", steps(None, "blue"),
         "Outlook clients connected right now (MAPI over HTTP).", novalue="-"),
    tile("OWA users", f"sum(windows_exchange_owa_current_unique_users{{{EXI}}})", steps(None, "blue"), "People using Outlook on the web right now.", novalue="-"),
    tile("Mobile devices", f"sum(windows_exchange_activesync_ping_cmds_pending{{{EXI}}})", steps(None, "blue"),
         "Phones / tablets holding an ActiveSync connection open (pending ping commands).", novalue="-"),
    tile("Mail in (15 min)", "sum(cabi_exchange_messages_external_in_15m)", steps(None, "blue"), "Messages received from the internet in the last 15 minutes.", novalue="-"),
    tile("Mail out (15 min)", "sum(cabi_exchange_messages_external_out_15m)", steps(None, "blue"), "Messages sent to the internet in the last 15 minutes.", novalue="-"),
    tile("Data age", "(time() - min(cabi_exchange_last_run_timestamp)) / 60", LO(30, 60),
         "Minutes since the Exchange check script last ran (every 15 minutes) on the slowest server.", unit="m", novalue="not installed"))
ex.section("Exchange - mail flow",
    chart("Messages per 15 minutes", [("sum by (event) (cabi_exchange_messages_15m)", "{{event}}")],
          "Message tracking events every 15 minutes, both servers. RECEIVE = accepted, DELIVER = into a mailbox, SEND = handed on (e.g. to the internet), FAIL = bounced."),
    chart("Transport queues", [(f"sum by (instance) (windows_exchange_transport_queues_external_active_remote_delivery{{{EXI}}})", "{{instance}} to internet"),
                               (f"sum by (instance) (windows_exchange_transport_queues_internal_active_remote_delivery{{{EXI}}})", "{{instance}} internal"),
                               (f"sum by (instance) (windows_exchange_transport_queues_active_mailbox_delivery{{{EXI}}})", "{{instance}} to mailboxes"),
                               (f"sum by (instance) (windows_exchange_transport_queues_retry_mailbox_delivery{{{EXI}}})", "{{instance}} retrying")],
          "Live queue lengths from the transport performance counters. Normally near zero."),
    table("Queues with mail in them", ["cabi_exchange_queue_messages > 0"],
          [("server", "Server"), ("queue", "Queue"), ("type", "Type"), ("status", "Status"), ("next_hop", "Next hop"), ("Value", "Messages"), ("last_error", "Last error")],
          "Every queue holding messages at the last check. Status Retry plus a Last error usually explains it (remote server down, DNS, TLS).",
          sort=[{"displayName": "Messages", "desc": True}], novalue="All queues empty"))
ex.section("Exchange - Outlook, OWA and mobile",
    chart("Outlook (RPC) latency", [(f"max by (instance) (windows_exchange_rpc_avg_latency_sec{{{EXI}}}) * 1000", "{{instance}}")],
          "Average time to answer Outlook requests. Under 50 ms is good; over 100 ms users notice.", unit="ms"),
    chart("Client access processing time", [(f"max by (instance, name) (windows_exchange_http_proxy_avg_cas_processing_latency_sec{{{EXI}}}) * 1000", "{{instance}} {{name}}")],
          "Time the front end takes per request, by protocol (OWA, ActiveSync, EWS, MAPI, Autodiscover...).", unit="ms"),
    chart("Active users", [(f"sum by (instance) (windows_exchange_mapihttp_emsmdb_active_user_count{{{EXI}}})", "{{instance}} Outlook"),
                           (f"sum by (instance) (windows_exchange_owa_current_unique_users{{{EXI}}})", "{{instance}} OWA"),
                           (f"sum by (instance) (windows_exchange_activesync_ping_cmds_pending{{{EXI}}})", "{{instance}} mobile")],
          "Connected Outlook, Outlook on the web and mobile users per server."),
    chart("Directory (AD) lookups", [(f"max by (instance) (windows_exchange_ldap_search_time_sec{{{EXI}}}) * 1000", "{{instance}} search"),
                                     (f"max by (instance) (windows_exchange_ldap_read_time_sec{{{EXI}}}) * 1000", "{{instance}} read")],
          "Time Exchange waits for Active Directory. Over 50 ms slows everything down - check the domain controllers.", unit="ms"))
ex.section("Exchange - databases",
    table("Mailbox databases", ["max by (database, server, edb_drive, log_drive) (cabi_exchange_db_mounted)", "max by (database, server) (cabi_exchange_db_size_bytes)",
                                "max by (database, server) (cabi_exchange_db_whitespace_bytes)", "max by (database, server) (cabi_exchange_db_mailboxes)",
                                "max by (database, server) (cabi_exchange_db_last_full_backup_timestamp) * 1000", "max by (database, server) (cabi_exchange_db_circular_logging)"],
          [("database", "Database"), ("server", "Mounted on"), ("Value #A", "Mounted"), ("Value #D", "Mailboxes"), ("Value #B", "Size"), ("Value #C", "White space"),
           ("Value #E", "Last full backup"), ("Value #F", "Circular logging"), ("edb_drive", "DB drive"), ("log_drive", "Log drive")],
          "Each database: where it is mounted, size, free space inside the file, mailboxes, and the last Exchange-aware full backup. "
          "'never' backup + circular logging off = transaction logs are never truncated and will fill the log drive.",
          overrides=[_col("Mounted", *_BG([("1", "Mounted", "green"), ("0", "DISMOUNTED", "red")])), _mb("Size"), _mb("White space"),
                     _col("Last full backup", {"id": "unit", "value": "dateTimeFromNow"}, {"id": "mappings", "value": [{"type": "value", "options": {"0": {"text": "never"}}}]}),
                     _col("Circular logging", *_BG([("0", "Off", "transparent"), ("1", "ON", "orange")]))]),
    table("Database copies (DAG)", ["max by (database, server, status, active) (cabi_exchange_db_copy_status)", "max by (database, server) (cabi_exchange_db_copy_queue)",
                                    "max by (database, server) (cabi_exchange_db_replay_queue)", "max by (database, server, state) (cabi_exchange_db_content_index_healthy)"],
          [("database", "Database"), ("server", "Copy on"), ("active", "Active"), ("status", "Status"), ("Value #B", "Copy queue"), ("Value #C", "Replay queue"), ("state", "Search index")],
          "Every copy of every database. Status should be Mounted (active) or Healthy (passive); queues near 0; search index Healthy.",
          overrides=[_col("Status", {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                          {"id": "mappings", "value": [{"type": "regex", "options": {"pattern": "Mounted|Healthy", "result": {"color": "green", "index": 0}}},
                                                       {"type": "regex", "options": {"pattern": ".*", "result": {"color": "red", "index": 1}}}]})]),
    chart("Database size", [("max by (database) (cabi_exchange_db_size_bytes)", "{{database}}")], "Size of each mailbox database file over time.", unit="decbytes"),
    table("Disk space on the Exchange servers", [f"100 * windows_logical_disk_free_bytes{{{EXI}}} / windows_logical_disk_size_bytes{{{EXI}}}",
                                                 f"windows_logical_disk_free_bytes{{{EXI}}}"],
          [("instance", "Server"), ("volume", "Drive"), ("Value #A", "Free %"), ("Value #B", "Free")],
          "Database and log drives filling up dismount databases - Exchange stops a database when its log drive is full.",
          sort=[{"displayName": "Free %", "desc": False}],
          overrides=[_col("Free %", {"id": "unit", "value": "percent"}, {"id": "decimals", "value": 0},
                          {"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, "red", 10, "orange", 20, "green")}},
                          {"id": "color", "value": {"mode": "thresholds"}}, {"id": "custom.cellOptions", "value": {"type": "color-background"}}), _mb("Free")]))
ex.section("Exchange - health, certificates and version",
    table("Health sets not healthy", ["cabi_exchange_health < 1"], [("server", "Server"), ("healthset", "Health set"), ("group", "Group"), ("state", "State")],
          "Managed Availability health sets that are Unhealthy, Degraded or Repairing. Get-HealthReport -Identity <server> | ? AlertValue -ne Healthy for detail.",
          novalue="All health sets healthy"),
    table("Certificates", ["cabi_exchange_cert_expiry_timestamp * 1000", "(cabi_exchange_cert_expiry_timestamp - time()) / 86400"],
          [("server", "Server"), ("subject", "Certificate"), ("services", "Used for"), ("self_signed", "Self-signed"), ("Value #A", "Expires"), ("Value #B", "Days left"), ("thumbprint", "Thumbprint (end)")],
          "Every certificate on the Exchange servers. The ones 'Used for' IIS / SMTP matter; 'None' are spare.", sort=[{"displayName": "Days left", "desc": False}],
          overrides=[_col("Expires", {"id": "unit", "value": "dateTimeAsLocalNoDateIfToday"}),
                     _col("Days left", {"id": "decimals", "value": 0}, {"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, "red", 14, "orange", 30, "green")}},
                          {"id": "color", "value": {"mode": "thresholds"}}, {"id": "custom.cellOptions", "value": {"type": "color-background"}})]),
    table("Version and maintenance", ["max by (server, product, build, edition, roles) (cabi_exchange_version_info)",
                                      'max by (server) (cabi_exchange_component_active{component="ServerWideOffline"})'],
          [("server", "Server"), ("product", "Exchange"), ("build", "Build"), ("edition", "Edition"), ("roles", "Roles"), ("Value #B", "In service")],
          "Exchange version and cumulative update / security update build per server. 2016 / 2019 are out of support - plan the move to Subscription Edition.",
          overrides=[_col("Exchange", *_BG([("SE", "SE (supported)", "green"), ("2019", "2019 - out of support", "red"), ("2016", "2016 - out of support", "red")])),
                     _col("In service", *_BG([("1", "In service", "green"), ("0", "MAINTENANCE MODE", "orange")]))]))
ex.section("Exchange - server resources",
    chart("CPU used", [(f'100 * (1 - avg by (instance) (rate(windows_cpu_time_total{{{EXI},mode="idle"}}[5m])))', "{{instance}}")], "CPU use on each Exchange server.", unit="percent", hi=100),
    chart("Memory used", [(f"100 * (1 - max by (instance) (windows_memory_available_bytes{{{EXI}}}) / max by (instance) (windows_memory_physical_total_bytes{{{EXI}}}))", "{{instance}}")],
          "Memory in use. Exchange deliberately uses most of the RAM for its database cache, so 80-90% is normal.", unit="percent", hi=100))

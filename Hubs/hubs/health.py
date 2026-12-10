"""Service Health hub - the front door for the CIO and senior management (folder '1. Service Health')."""
import os
from cabi_dash import Hub, tile, gauge, chart, geomap, table, text, HI, LO, steps, RED, AMBER, GREEN

HUB = Hub("cabi-hub-health", "Service Health", folder="1. Service Health", time="now-7d", refresh="5m", tags=["overview", "management"],
          description="Service Health: executive summary, overall status, director scorecard, estate at a glance, world map and cost. Built by publish_hubs.py - do not edit in Grafana.")
HUB.annotate("critical", "releases")
SOC, NOC, DEV = "/d/cabi-hub-soc", "/d/cabi-hub-noc", "/d/cabi-hub-dev"
AV = HI(99.5, 99)                                   # availability: green 99.5%+, amber 99-99.5%, red under 99%
pct = dict(unit="percent", decimals=2, novalue="-")

ex = HUB.tab("Executive summary")
ex.section("Service availability - last 30 days",
    tile("Public websites", 'avg(uptimerobot_monitor_uptime_ratio{account="main",period="30d"})', AV,
         "Average 30-day uptime of the public websites UptimeRobot watches from outside.", f"{DEV}?dtab=websites", **pct),
    tile("Operations services", 'avg(uptimerobot_monitor_uptime_ratio{account="operations",period="30d"})', AV,
         "Average 30-day uptime of the services on the Operations UptimeRobot account.", f"{NOC}?dtab=uptime", **pct),
    tile("Internet circuits", '100 * avg_over_time(min(fortigate_switch_port_up{job="fortigate",switch=~"H-426E|G-426E",port="port16"})[30d:5m])', AV,
         "Share of time both HQ internet circuits (BT and Vodafone) were up, from the FortiSwitch ports they plug into. Last 30 days or since monitoring started.", f"{NOC}?dtab=network", **pct),
    tile("Internal sites", '100 * avg(avg_over_time(probe_success{job!~"circuit-ping|site-ping"}[30d]))', AV,
         "Share of time the internal websites and services answered the monitoring probes.", f"{NOC}?dtab=overview", **pct),
    tile("Windows servers", '100 * avg(avg_over_time(up{job="windows"}[30d]))', AV,
         "Share of time the monitored Windows servers were reachable.", f"{NOC}?dtab=servers", **pct),
    tile("Kubernetes platform", '100 * avg(avg_over_time(up{job="apiserver"}[30d]))', AV,
         "Share of time the on-prem Kubernetes control plane was up (the platform the internal apps run on).", "/d/cabi-hub-k8s", **pct))
ex.section("Security and compliance",
    gauge("NIST CSF score", 'max(cabi:nist_function_score{function="ALL"})', steps(None, RED, 60, AMBER, 85, GREEN),
          "NIST Cybersecurity Framework 2.0 self-assessment: % of checks passing.", f"{SOC}?dtab=overview"),
    gauge("Microsoft Secure Score", 'max(ms_secure_score_percent)', steps(None, RED, 50, AMBER, 70, GREEN),
          "Microsoft Secure Score as % of the maximum. Target 70%+.", f"{SOC}?dtab=microsoft"),
    gauge("MFA registered", '100 * max(secextra_users_mfa_registered) / max(secextra_users{type="member"})', steps(None, RED, 90, AMBER, 98, GREEN),
          "Staff accounts with multi-factor sign-in registered. Cyber Essentials needs every cloud user covered.", f"{SOC}?dtab=identity"),
    gauge("Patch compliance", '100 * sum(heimdal_endpoints_compliant) / sum(heimdal_endpoints_active)', steps(None, RED, 90, AMBER, 98, GREEN),
          "Laptops and servers fully patched (Heimdal). Target 98%.", f"{SOC}?dtab=patching"),
    gauge("Device compliance", '100 * sum(ms_intune_devices{compliance="compliant"}) / sum(ms_intune_devices)', steps(None, RED, 85, AMBER, 95, GREEN),
          "Intune-managed devices meeting the security policy.", f"{SOC}?dtab=microsoft"))
ex.section("Needs attention now",
    tile("Critical alerts", 'count(ALERTS{alertstate="firing",severity="critical"}) or vector(0)', LO(1, 1),
         "Critical alerts firing right now, all areas.", f"{NOC}?dtab=alerts"),
    tile("Security incidents (high)", 'sum(ms_incidents_open{severity=~"high|critical"}) or vector(0)', LO(1, 1),
         "Open high or critical Microsoft Defender incidents.", f"{SOC}?dtab=microsoft"),
    tile("Exec sign-in failures 24h", 'sum(login_exec_failures_24h{job="logins"}) or vector(0)', LO(1, 10),
         "Failed sign-ins to executive team accounts in the last 24 hours.", f"{SOC}?dtab=identity"),
    tile("Backups failed", 'count(veeam_job_last_result == 2) or vector(0)', LO(1, 1),
         "Veeam backup jobs whose last run failed.", f"{NOC}?dtab=backups"),
    tile("Servers behind on patches", 'max(server_os_compliance{state="Updates over 14 days"}) or vector(0)', LO(1, 5),
         "Servers missing critical/important updates for over 14 days (a Cyber Essentials automatic fail).", f"{NOC}?dtab=servers"))
ex.section("Availability trend",
    chart("Daily availability", [
        ('avg(uptimerobot_monitor_uptime_ratio{account="main",period="1d"})', "Public websites"),
        ('100 * avg_over_time(min(fortigate_switch_port_up{job="fortigate",switch=~"H-426E|G-426E",port="port16"})[1d:5m])', "Internet circuits"),
        ('100 * avg(avg_over_time(probe_success{job!~"circuit-ping|site-ping"}[1d]))', "Internal sites"),
        ('100 * avg(avg_over_time(up{job="windows"}[1d]))', "Windows servers")],
        "Availability per day. Red markers are critical alerts, blue markers are releases.", unit="percent", lo=95, hi=100))

HUB.tab_from("Overview", "cabi-overview", names={"cabi-overview": "Service health"})
HUB.tab_from("Director scorecard", "cabi-director", names={"cabi-director": "Director scorecard"})
HUB.tab_from("Estate at a glance", "cabi-estate-honeycomb", names={"cabi-estate-honeycomb": "Estate"})
if os.path.exists(os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "sites.yaml")):
    def col(name, *props): return {"matcher": {"id": "byName", "options": name}, "properties": list(props)}
    STATUS = [{"id": "mappings", "value": [{"type": "value", "options": {"1": {"text": "OK", "index": 0}, "0.5": {"text": "Degraded", "index": 1},
                                                                     "0": {"text": "DOWN", "index": 2},
                                                                     "-1": {"text": "Not monitored", "index": 3}}}]},
              {"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, "#808080", 0, RED, 0.5, AMBER, 1, GREEN)}},
              {"id": "color", "value": {"mode": "thresholds"}}, {"id": "custom.cellOptions", "value": {"type": "color-background"}},
              {"id": "custom.width", "value": 100}]
    ex.section("CABI offices",
        tile("Sites with a problem", "count(cabi:site_status >= 0 < 1) or vector(0)", LO(1, 1),
             "CABI sites (offices, iOmart, Netherlands) where the VPN to HQ or another check is failing. 0 = every site connected.",
             "/d/cabi-hub-health?dtab=world-map"),
        tile("Sites connected", "count(cabi:site_status == 1) or vector(0)", steps(None, "blue"),
             "CABI sites with every check OK. Grey (not monitored yet) sites are not counted.", "/d/cabi-hub-health?dtab=world-map"))
    wm = HUB.tab("World map")
    wm.section("CABI sites",
        geomap("CABI sites worldwide", "cabi:site_status",
               "Each CABI site on the WAN (from the CABI Global Sites diagram). Green = all checks OK (VPN to HQ up, and for HQ/Silwood the "
               "FortiGate and circuits), amber = some failing, red = all failing, grey = not monitored yet. Hover a dot for link speed and public IP. "
               "Sites and checks are in ~/hubs/sites.yaml (python3 worldmap.py --check to test).", centre=(25, 40), zoom=2),
        table("Sites", ["cabi:site_status", "cabi:site_checks_failing", "cabi:site_rtt_ms", "cabi:site_loss_pct"],
              [("site", "Site"), ("region", "Region"), ("Value #A", "Status"), ("Value #B", "Checks failing"), ("link", "Link"),
               ("Value #C", "Latency"), ("Value #D", "Loss"), ("ip", "Public IP")],
              "One row per site. Latency and loss: the Meraki VPN between the site and the HQ hub, last 15 minutes "
              "(for non-Meraki sites, a ping from the cluster where one is set up). For information - they don't change the status.",
              sort=[{"displayName": "Status", "desc": False}],
              overrides=[col("Status", *STATUS), col("Checks failing", {"id": "decimals", "value": 0}),
                         col("Loss", {"id": "unit", "value": "percent"}, {"id": "decimals", "value": 1}, {"id": "noValue", "value": "-"},
                             {"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, GREEN, 1, AMBER, 5, RED)}},
                             {"id": "color", "value": {"mode": "thresholds"}}, {"id": "custom.cellOptions", "value": {"type": "color-text"}}),
                         col("Latency", {"id": "unit", "value": "ms"}, {"id": "decimals", "value": 0}, {"id": "noValue", "value": "-"},
                             {"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, GREEN, 200, AMBER, 400, RED)}},
                             {"id": "color", "value": {"mode": "thresholds"}}, {"id": "custom.cellOptions", "value": {"type": "color-text"}})]),
        table("Checks per site", ["cabi:site_check"], [("site", "Site"), ("check", "Check"), ("Value", "Result")],
              "Every check behind the colours above. Meraki checks: the site's MX is online, and the HQ Meraki hub can reach it over AutoVPN. VPN checks for Silwood, iOmart and Azure: the IPsec tunnel on the HQ / Silwood FortiGate.",
              sort=[{"displayName": "Result", "desc": False}], overrides=[col("Result", *STATUS)]))
HUB.tab_from("Cost", "cabi-aks-cost", names={"cabi-aks-cost": "AKS and Azure cost"})

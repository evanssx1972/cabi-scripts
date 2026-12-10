#!/usr/bin/env python3
"""Builds cyber-essentials-dashboard.json (uid cabi-cyber-essentials) - Cyber Essentials Plus readiness from data Grafana already collects.
Sources: laptop-estate (job=laptops), FortiGate (job=fortigate), Nessus (job=nessus), windows_exporter (job=windows), FortiClient EMS (job=ems),
Trend Vision One (job=tv1), Microsoft security (job=mssecurity), AD DCs (job=ad-dc), failed logins (job=logins).
   python3 build_ce_dashboard.py  ->  cyber-essentials-dashboard.json   (import into the Security folder)"""
import json

DS = {"type": "prometheus", "uid": "${datasource}"}
P, NID = [], [0]


def nid():
    NID[0] += 1
    return NID[0]


def tgt(expr, ref='A', legend='', table=False):
    t = {"refId": ref, "datasource": DS, "expr": expr, "instant": True, "range": False, "legendFormat": legend}
    if table: t["format"] = "table"
    return t


def z(expr): return f'(({expr}) or vector(0))'          # a missing feed counts as 0 instead of blanking the sum


def row(title, y): P.append({"id": nid(), "type": "row", "title": title, "collapsed": False, "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []})


def text(md, x, y, w, h, title=''):
    P.append({"id": nid(), "type": "text", "title": title, "gridPos": {"x": x, "y": y, "w": w, "h": h}, "options": {"mode": "markdown", "content": md}})


def steps(*pairs):
    s = [{"color": pairs[0], "value": None}]
    for i in range(2, len(pairs), 2): s.append({"color": pairs[i], "value": pairs[i + 1]})
    return s


def stat(title, expr, x, y, w=4, h=4, desc='', st=None, unit='none', novalue='No data', link=None, big=False):
    p = {"id": nid(), "type": "stat", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
         "targets": [tgt(expr)],
         "fieldConfig": {"defaults": {"unit": unit, "decimals": 0, "noValue": novalue, "color": {"mode": "thresholds"},
                                      "thresholds": {"mode": "absolute", "steps": st or steps('green', 0, 'red', 1)},
                                      "links": [{"title": link[0], "url": link[1]}] if link else []}, "overrides": []},
         "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}, "colorMode": "background", "graphMode": "none",
                     "justifyMode": "center", "textMode": "value", "orientation": "auto", "wideLayout": True, "showPercentChange": False,
                     **({"text": {"valueSize": 46}} if big else {})}}
    P.append(p)


def bars(title, expr, legend, x, y, w, h, desc='', color='blue', overrides=None):
    P.append({"id": nid(), "type": "bargauge", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": [tgt(f'sort_desc({expr})', legend=legend)],
              "fieldConfig": {"defaults": {"decimals": 0, "min": 0, "color": {"mode": "fixed", "fixedColor": color}}, "overrides": overrides or []},
              "options": {"orientation": "horizontal", "displayMode": "basic", "showUnfilled": True, "valueMode": "color", "namePlacement": "left",
                          "sizing": "manual", "minVizHeight": 16, "maxVizHeight": 22, "text": {"titleSize": 12, "valueSize": 13},
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})


def table(title, exprs, x, y, w, h, desc, rename, keep, sort=None, overrides=None, ts_cols=()):
    t = [tgt(e, chr(65 + i), table=True) for i, e in enumerate(exprs)]
    P.append({"id": nid(), "type": "table", "title": title, "description": desc, "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
              "targets": t,
              "transformations": ([{"id": "merge", "options": {}}] if len(exprs) > 1 else []) + [
                  {"id": "organize", "options": {"excludeByName": {"Time": True, "job": True, "instance": True} if "instance" not in keep else {"Time": True, "job": True},
                                                 "renameByName": rename, "indexByName": {k: i for i, k in enumerate(keep)}}},
                  {"id": "filterFieldsByName", "options": {"include": {"names": [rename.get(k, k) for k in keep]}}}],
              "fieldConfig": {"defaults": {"custom": {"align": "left", "filterable": True}, "noValue": "None"},
                              "overrides": (overrides or []) + [{"matcher": {"id": "byName", "options": c}, "properties": [{"id": "unit", "value": u}]} for c, u in ts_cols]},
              "options": {"showHeader": True, "cellHeight": "sm", "footer": {"show": True, "reducer": ["count"], "countRows": True, "fields": ""},
                          **({"sortBy": [{"displayName": sort[0], "desc": sort[1]}]} if sort else {})}})


def colour(name, mapping):
    return {"matcher": {"id": "byName", "options": name}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
                                                                          {"id": "mappings", "value": mapping}]}


def rx(pat, c): return {"matcher": {"id": "byRegexp", "options": pat}, "properties": [{"id": "color", "value": {"mode": "fixed", "fixedColor": c}}]}


LAP = 'laptop_os_compliance'
# ---------------- failing-item counts per control (also used by the overview tiles)
FW_BAD = z(r'count(fortigate_info{version=~"v?(5|6)\\..*|v?7\\.[02]\\..*"})') + ' + ' + z('count(fortigate_switch_end_of_support_timestamp < time())')
SC_BAD = z('count(nessus_host_eol_findings > 0)')
UP_LAPTOPS = z(r'sum(' + LAP + r'{state=~"Windows 10|Feature update out of support|Cumulative updates 2\\+ months behind"})')
UP_SERVERS = z('count(count by (instance) (windows_update_pending_info{job="windows",severity=~"Critical|Important"}))')
UP_BAD = UP_LAPTOPS + ' + ' + UP_SERVERS
UA_BAD = z('max(laptop_issue_devices{issue=~"User.s AD account disabled.*"})') + ' + ' + z('max(ms_risky_users_total)')
MW_BAD = z('sum(laptop_required_agent{agent=~"Trend|FortiClient",state="missing"})') + ' + ' + \
         z('sum(ems_problem_endpoints{problem=~"AV off|Real-time protection off|AV signatures out of date"})')

y = 0
text("""## Cyber Essentials Plus readiness
Assessed against **Cyber Essentials Requirements for IT Infrastructure v3.3** (*Danzell* question set, in force since 27 April 2026): five technical controls across **every in-scope device** - laptops, desktops, servers, network devices and cloud services.
**Automatic fails under v3.3:** high/critical security updates not applied **within 14 days** of release, and **MFA not enabled on any cloud service** that offers it. For CE+ the assessor samples devices - one bad sampled device can fail the control.
Each tile below = number of items failing that control right now (green = 0). Detail for each control is further down; the laptop fixes are worked from the [Laptop Estate helpdesk worklist](/d/cabi-laptops).""",
     0, y, 24, 4)
y += 4
row("The five controls - items failing now", y); y += 1
for i, (nm, expr, desc) in enumerate((
        ("1. Firewalls", FW_BAD, "FortiGates on an unsupported FortiOS branch (6.x, 7.0, 7.2) + FortiSwitches past end of support."),
        ("2. Secure configuration", SC_BAD, "Hosts where Nessus found unsupported (end-of-life) software. Unsupported software must be removed or isolated."),
        ("3. Security updates", UP_BAD, "Laptops on Windows 10 / an out-of-support feature update / 2+ months behind on patches, plus servers with Critical or Important Windows updates pending. AUTO-FAIL if not fixed within 14 days."),
        ("4. User access control", UA_BAD, "Laptops still assigned to users whose AD account is disabled (leavers) + Entra ID risky users. MFA coverage is not collected yet - see below."),
        ("5. Malware protection", MW_BAD, "Laptops missing Trend XDR or FortiClient, plus FortiClient endpoints with AV / real-time protection off or old signatures."))):
    stat(nm, expr, i * 4, y, w=4, h=5, desc=desc, big=True)
stat("MFA on cloud services", 'max(cabi_ce_mfa_coverage_percent)', 20, y, w=4, h=5, unit='percent', novalue='Not collected',
     st=steps('red', 0, 'orange', 95, 'green', 100), desc="AUTO-FAIL if any cloud service that offers MFA does not enforce it for every user. Needs the Entra MFA collector (Graph AuditLog.Read.All + UserAuthenticationMethod.Read.All).")
y += 5

row("Scope - devices the assessment covers", y); y += 1
for i, (nm, expr, desc) in enumerate((
        ("Laptops in use", 'sum(laptop_devices{class="laptop",status="Active"})', "Seen by any tool in 30 days (Laptop Estate)."),
        ("Desktops in use", 'sum(laptop_devices{class="desktop",status="Active"})', "End-user desktops seen in 30 days."),
        ("Unclassified devices", 'sum(laptop_devices{class="unknown",status="Active"})', "Active devices we could not classify - check whether they are in scope."),
        ("Windows servers reporting", 'count(up{job="windows"} == 1)', "Servers with windows_exporter. Servers without it are not visible here."),
        ("Network devices", f'{z("count(fortigate_info)")} + {z("count(fortigate_switch_up)")}', "FortiGates + FortiLink switches."),
        ("Hosts scanned by Nessus", 'max(nessus_hosts_total)', "Hosts in the latest Nessus scans (VLAN 4 and 5)."))):
    stat(nm, expr, i * 4, y, w=4, h=4, desc=desc, st=steps('blue', 0) if nm != "Unclassified devices" else steps('green', 0, 'orange', 1))
y += 4

row("1. Firewalls - boundary firewalls and routers", y); y += 1
text("""**Requirement:** every device has a firewall; default admin passwords changed; admin interface not reachable from the internet (or protected by MFA / IP allow-list); inbound rules documented, approved and removed when no longer needed; **firmware supported and high/critical fixes applied within 14 days**.
**Evidence from here:** FortiOS branch and switch firmware support, failed admin logins. **Check by hand:** rule review, no default passwords, admin access restricted.""", 0, y, 8, 8)
table("FortiGates", ['max by (site, hostname, model, version, build) (fortigate_info)'], 8, y, 9, 8,
      "FortiOS 7.2 reached end of support 30 Sep 2026 - 7.4 / 7.6 are supported.", {"site": "Site", "hostname": "FortiGate", "model": "Model", "version": "FortiOS", "build": "Build"},
      ["site", "hostname", "model", "version", "build"],
      overrides=[{"matcher": {"id": "byName", "options": "FortiOS"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}},
                  {"id": "mappings", "value": [{"type": "regex", "options": {"pattern": "v?(5|6)\\..*|v?7\\.[02]\\..*", "result": {"color": "red", "index": 0}}},
                                               {"type": "regex", "options": {"pattern": "v?7\\.[4-9]\\..*|v?8\\..*", "result": {"color": "green", "index": 1}}}]}]}])
stat("Firewall admin login failures 24h", 'sum(login_failures_24h{job="logins",source="FortiGate",category="Firewall admin login"})', 17, y, w=7, h=4,
     st=steps('green', 0, 'orange', 1, 'red', 10), novalue='0', desc="Failed admin logins to the FortiGates (from FortiAnalyzer). Repeated failures = someone trying the admin interface.")
stat("Switches past end of support", z('count(fortigate_switch_end_of_support_timestamp < time())'), 17, y + 4, w=7, h=4,
     desc="FortiSwitches whose hardware end-of-support date has passed - they no longer get firmware fixes.")
y += 8

row("2. Secure configuration - remove what isn't needed, no unsupported software", y); y += 1
text("""**Requirement:** remove or disable unnecessary software, accounts and services; change default passwords; disable auto-run; device unlock (PIN/password/biometric) on every end-user device; **no unsupported (end-of-life) software** - remove it or put it in an isolated sub-set out of scope.
**Evidence from here:** Nessus 'unsupported software' findings, the [EOL catalogue](/dashboards?query=EOL). **Check by hand:** auto-run off (GPO), screen lock policy, local accounts.""", 0, y, 8, 9)
stat("Hosts with unsupported software", SC_BAD, 8, y, w=4, h=4, desc="Nessus hosts with at least one end-of-life finding.")
stat("EOL findings", 'sum(nessus_host_eol_findings)', 8, y + 4, w=4, h=5, st=steps('green', 0, 'orange', 1, 'red', 20), novalue='0')
table("Unsupported software found by Nessus", ['max by (host, plugin, severity, cves) (nessus_finding{eol="1"})'], 12, y, 12, 9,
      "Each end-of-life product per host from the latest Nessus scan. Upgrade, remove, or move the host out of scope.",
      {"host": "Host", "plugin": "Finding", "severity": "Severity", "cves": "CVEs"}, ["host", "plugin", "severity", "cves"], sort=("Host", False))
y += 9

row("3. Security update management - supported software, high/critical fixes within 14 days (AUTO-FAIL)", y); y += 1
stat("Laptops: Windows 10", z('sum(' + LAP + '{state="Windows 10"})'), 0, y, w=4, novalue='0', desc="Unsupported OS.")
stat("Laptops: feature update out of support", z('sum(' + LAP + '{state="Feature update out of support"})'), 4, y, w=4, novalue='0', desc="Windows 11 22H2/23H2 or Pro 24H2.")
stat("Laptops: patches 2+ months behind", z('sum(' + LAP + '{state="Cumulative updates 2+ months behind"})'), 8, y, w=4, novalue='0', desc="Over the 14-day limit.")
stat("Laptops: this month's patch outstanding", z('sum(' + LAP + '{state="This month\'s update outstanding"})'), 12, y, w=4, novalue='0', st=steps('green', 0, 'orange', 1),
     desc="Must be installed within 14 days of Patch Tuesday.")
stat("Servers: Critical/Important updates pending", UP_SERVERS, 16, y, w=4, desc="Windows servers where Windows Update reports Critical or Important updates not installed.")
stat("Servers: reboot pending", z('count(max by (instance) (cabi_reboot_pending_any{job="windows"}) == 1)'), 20, y, w=4, st=steps('green', 0, 'orange', 1), novalue='0',
     desc="Updates installed but not active until the server restarts.")
y += 4
bars("Servers - missing Critical / Important updates", 'count by (instance) (windows_update_pending_info{job="windows",severity=~"Critical|Important"})', '{{instance}}', 0, y, 8, 9,
     desc="Number of missing Critical/Important updates per server (Windows Update, checked every 6 hours). Patched with Heimdal.", color='red')
table("Nessus - critical and high findings per host", ['max by (host) (nessus_host_findings{severity="critical"})', 'max by (host) (nessus_host_findings{severity="high"})',
                                                       'max by (host) (nessus_host_kev_findings)'], 8, y, 8, 9,
      "Latest Nessus scan. KEV = vulnerabilities known to be exploited (CISA list) - fix first.",
      {"host": "Host", "Value #A": "Critical", "Value #B": "High", "Value #C": "Known exploited"}, ["host", "Value #A", "Value #B", "Value #C"], sort=("Critical", True),
      overrides=[{"matcher": {"id": "byRegexp", "options": "Critical|Known exploited"}, "properties": [{"id": "custom.cellOptions", "value": {"type": "color-text"}},
                  {"id": "thresholds", "value": {"mode": "absolute", "steps": [{"color": "green", "value": None}, {"color": "red", "value": 1}]}}]}])
P.append({"id": nid(), "type": "bargauge", "title": "Security software out of date", "datasource": DS, "gridPos": {"x": 16, "y": y, "w": 8, "h": 9},
          "description": "Security software must itself be supported and updated.",
          "targets": [tgt('max(ems_problem_endpoints{problem="FortiClient out of date"})', 'A', 'FortiClient version out of date'),
                      tgt('max(ems_problem_endpoints{problem="AV signatures out of date"})', 'B', 'FortiClient AV signatures out of date'),
                      tgt('max(tv1_problem_endpoints{problem="Agent out of date"})', 'C', 'Trend agent out of date'),
                      tgt('max(tv1_problem_endpoints{problem="Components out of date"})', 'D', 'Trend components out of date')],
          "fieldConfig": {"defaults": {"decimals": 0, "min": 0, "noValue": "0", "color": {"mode": "thresholds"},
                                       "thresholds": {"mode": "absolute", "steps": [{"color": "green", "value": None}, {"color": "orange", "value": 1}, {"color": "red", "value": 20}]}}, "overrides": []},
          "options": {"orientation": "horizontal", "displayMode": "basic", "showUnfilled": True, "valueMode": "color", "namePlacement": "left",
                      "sizing": "manual", "minVizHeight": 16, "maxVizHeight": 22, "text": {"titleSize": 12, "valueSize": 13},
                      "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})
y += 9

row("4. User access control - only the access people need, MFA everywhere it is offered (AUTO-FAIL)", y); y += 1
text("""**Requirement:** a process to create and approve accounts; **remove accounts when people leave**; admin accounts only for admin work (separate from email/web); **MFA on every cloud service that offers it** (Microsoft 365/Entra, Freshservice, PDQ, Trend, Xensam, AWS, etc.) - missing MFA is an automatic fail under v3.3; passwords: 12+ characters, or 8+ with MFA / throttling.
**Not collected yet:** MFA registration per user and admin-account count. Next step: add an Entra collector (Graph `/reports/authenticationMethods/userRegistrationDetails`, needs AuditLog.Read.All + UserAuthenticationMethod.Read.All on the Grafana-Security app) to fill the MFA tile.
**Check by hand:** MFA enforced on every third-party cloud admin console listed above.""", 0, y, 10, 9)
stat("Leavers with a laptop", z('max(laptop_issue_devices{issue=~"User.s AD account disabled.*"})'), 10, y, w=5, h=4,
     desc="Laptops whose last/assigned user's AD account is disabled - recover the device.", link=("Laptop list", "/d/cabi-laptops?var-issue=User%27s%20AD%20account%20disabled%20%28leaver%3F%29"))
stat("Entra risky users", 'max(ms_risky_users_total)', 15, y, w=5, h=4, novalue='0', desc="Entra ID Protection: users at risk or confirmed compromised.")
stat("AD lockouts 24h", 'sum(increase(addc_auth_failures_total{job="ad-dc",type="lockout"}[24h]))', 20, y, w=4, h=4, st=steps('green', 0, 'orange', 1, 'red', 20), novalue='0')
stat("Failed Entra sign-ins 24h", 'sum(login_failures_24h{job="logins",source="Entra ID",kind="failure"})', 10, y + 4, w=7, h=5, st=steps('green', 0, 'orange', 200, 'red', 1000), novalue='-',
     desc="Failed Microsoft 365 sign-ins (interrupts excluded). Spikes = password spraying - MFA is what stops these succeeding.")
stat("Password-spray IPs 24h", 'count(login_ip_distinct_users_24h{job="logins",source="Entra ID"} >= 10)', 17, y + 4, w=7, h=5, novalue='0',
     desc="IPs that tried 10+ different accounts.")
y += 9

row("5. Malware protection - anti-malware on every device, kept up to date", y); y += 1
stat("Laptops missing Trend XDR", z('max(laptop_required_agent{agent="Trend",state="missing"})'), 0, y, w=4, novalue='0')
stat("Laptops missing FortiClient", z('max(laptop_required_agent{agent="FortiClient",state="missing"})'), 4, y, w=4, novalue='0')
stat("FortiClient AV / real-time off", z('max(ems_problem_endpoints{problem=~"AV off"})') + ' + ' + z('max(ems_problem_endpoints{problem=~"Real-time protection off"})'), 8, y, w=4, novalue='0')
stat("AV signatures out of date", z('max(ems_problem_endpoints{problem="AV signatures out of date"})'), 12, y, w=4, novalue='0', st=steps('green', 0, 'orange', 1, 'red', 10))
stat("Trend endpoints with problems", 'max(tv1_endpoints_with_problems)', 16, y, w=4, novalue='0', st=steps('green', 0, 'orange', 1, 'red', 20),
     desc="Sensor disconnected, protection off or components out of date.")
stat("Malware detections 30d", 'max(ems_detections_30d)', 20, y, w=4, novalue='0', st=steps('blue', 0), desc="FortiClient detections - check each was quarantined.")
y += 4
bars("Defender for Endpoint - machine health", 'ms_mde_machines_by_health', '{{health}}', 0, y, 8, 7, color='blue',
     overrides=[rx("active", "green"), rx("inactive|.*impaired.*|nosensordata.*", "orange")])
bars("Trend - endpoint problems", 'tv1_problem_endpoints', '{{problem}}', 8, y, 8, 7, color='orange')
bars("FortiClient - endpoint problems (seen in 7 days)", 'ems_problem_endpoints', '{{problem}}', 16, y, 8, 7, color='orange')
y += 7

row("Evidence the assessor will ask for that Grafana cannot show", y); y += 1
text("""- **Scope statement**: legal entities, sites, networks and every cloud service in scope (v3.3: cloud services cannot be excluded).
- **Firewall rule review**: who approved each inbound rule and why; admin interface access restricted.
- **Account process**: joiner/leaver procedure, list of admin accounts and what they are used for.
- **MFA**: enforced for every user on every cloud service that offers it (export the Entra Conditional Access policies and third-party admin settings).
- **Device configuration**: auto-run disabled, screen lock / PIN policy, default passwords changed (GPO / Intune exports).
- **Software inventory**: Xensam report showing only supported software (pair with the Nessus EOL table above).
- **CE+ test**: the assessor samples laptops, desktops and servers - pick sample devices from the *Laptops not compliant on Windows* and *Helpdesk worklist* tables only after they are clean.""",
     0, y, 24, 6)


# ------------------------------------------------------------------ click-through: every tile opens the dashboard / list behind it
def laptop_panel(title):
    """viewPanel link to a panel of the Laptop Estate dashboard (found by title in the built JSON next to this script)."""
    try:
        for p_ in json.load(open('laptop-estate-dashboard.json'))['panels']:
            if p_.get('title', '').startswith(title): return f"/d/cabi-laptops?viewPanel={p_['id']}"
    except Exception: pass
    return '/d/cabi-laptops'


LEAVERS = "/d/cabi-laptops?var-issue=User%27s%20AD%20account%20disabled%20%28leaver%3F%29"
LINKS = {   # tile title -> (link text, url)
    "1. Firewalls": ("FortiGates and switches", "/d/cabi-network-hq"),
    "2. Secure configuration": ("Nessus - unsupported software", "/d/cabi-nessus"),
    "3. Security updates": ("Heimdal patching (servers + laptops)", "/d/cabi-heimdal"),
    "4. User access control": ("Laptops still with leavers", LEAVERS),
    "5. Malware protection": ("Laptops missing Trend / FortiClient", laptop_panel("Laptops missing an agent")),
    "MFA on cloud services": ("Microsoft security", "/d/cabi-ms-security"),
    "Laptops in use": ("Laptop Estate", "/d/cabi-laptops"),
    "Desktops in use": ("Desktops in the estate list", "/d/cabi-laptops?var-class=desktop"),
    "Unclassified devices": ("Unclassified devices", "/d/cabi-laptops?var-class=unknown"),
    "Windows servers reporting": ("Windows Server Health", "/d/cabi-windows"),
    "Network devices": ("Network - HQ", "/d/cabi-network-hq"),
    "Hosts scanned by Nessus": ("Nessus", "/d/cabi-nessus"),
    "Firewall admin login failures 24h": ("Failed logins", "/d/cabi-failed-logins"),
    "Switches past end of support": ("Network - HQ", "/d/cabi-network-hq"),
    "Hosts with unsupported software": ("Nessus", "/d/cabi-nessus"),
    "EOL findings": ("Nessus", "/d/cabi-nessus"),
    "Laptops: Windows 10": ("Laptops not compliant on Windows", laptop_panel("Laptops not compliant on Windows")),
    "Laptops: feature update out of support": ("Laptops not compliant on Windows", laptop_panel("Laptops not compliant on Windows")),
    "Laptops: patches 2+ months behind": ("Laptops not compliant on Windows", laptop_panel("Laptops not compliant on Windows")),
    "Laptops: this month's patch outstanding": ("Laptops not compliant on Windows", laptop_panel("Laptops not compliant on Windows")),
    "Servers: Critical/Important updates pending": ("Heimdal patching - servers", "/d/cabi-heimdal?var-type=Server"),
    "Servers: reboot pending": ("Windows Server Health", "/d/cabi-windows"),
    "Leavers with a laptop": ("Laptops still with leavers", LEAVERS),
    "Entra risky users": ("Microsoft security", "/d/cabi-ms-security"),
    "AD lockouts 24h": ("Failed logins", "/d/cabi-failed-logins"),
    "Failed Entra sign-ins 24h": ("Failed logins", "/d/cabi-failed-logins"),
    "Password-spray IPs 24h": ("Failed logins", "/d/cabi-failed-logins"),
    "Laptops missing Trend XDR": ("Laptops missing an agent", laptop_panel("Laptops missing an agent")),
    "Laptops missing FortiClient": ("Laptops missing an agent", laptop_panel("Laptops missing an agent")),
    "FortiClient AV / real-time off": ("FortiClient", "/d/cabi-forticlient"),
    "AV signatures out of date": ("FortiClient", "/d/cabi-forticlient"),
    "Trend endpoints with problems": ("Trend Vision One", "/d/cabi-tv1"),
    "Malware detections 30d": ("FortiClient", "/d/cabi-forticlient"),
}
for p_ in P:
    if p_.get('type') == 'stat' and p_['title'] in LINKS:
        txt, url = LINKS[p_['title']]
        p_['fieldConfig']['defaults']['links'] = [{"title": f"Open: {txt}", "url": url + ('&' if '?' in url else '?') + '${__url_time_range}', "oneClick": True}]
        p_['description'] = (p_.get('description') or '') + f" Click to open {txt}."
missing = [p_['title'] for p_ in P if p_.get('type') == 'stat' and p_['title'] not in LINKS]
if missing: print('tiles without a link:', missing)

dash = {"uid": "cabi-cyber-essentials", "title": "Cyber Essentials Plus readiness", "tags": ["security", "cabi", "compliance", "cyber-essentials"],
        "timezone": "browser", "schemaVersion": 39, "version": 1, "editable": True, "refresh": "30m", "time": {"from": "now-24h", "to": "now"},
        "links": [{"title": "Laptop Estate", "url": "/d/cabi-laptops", "type": "link"}, {"title": "SOC", "url": "/d/cabi-soc", "type": "link"},
                  {"title": "Windows Server Health", "url": "/d/cabi-windows", "type": "link"}, {"title": "Security dashboards", "type": "dashboards", "tags": ["security"], "asDropdown": True}],
        "templating": {"list": [{"name": "datasource", "label": "Data source", "type": "datasource", "query": "prometheus", "current": {}, "hide": 2}]},
        "annotations": {"list": []}, "panels": P}
json.dump(dash, open('cyber-essentials-dashboard.json', 'w'), indent=2, ensure_ascii=False)
print(len(P), 'panels written to cyber-essentials-dashboard.json')

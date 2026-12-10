#!/usr/bin/env python3
"""Builds the NIST CSF 2.0 profile for CABI from data Grafana already collects.
Writes two files:
   nist-csf-dashboard.json   source dashboard (uid cabi-nist-csf) -> import to Archive, shown as the "NIST CSF" tab of the SOC hub
   nist-rules.yaml           PrometheusRule: one pass/fail series per automated check (cabi:nist_check_pass), a score per
                             function (cabi:nist_function_score) and two alerts. Apply with kubectl apply -f nist-rules.yaml
Manual items (policy, training, restore tests...) come from nist-attestations.csv via the nist collector (job="nist").

Scoring: each automated check passes (1) when its value meets the target AND its data feed is reporting - a stale feed
is a fail, because we cannot evidence the control. Manual items: met = 1, partial = 0.5, not met = 0, review overdue = 0;
'not assessed' and 'n/a' are left out of the score (and counted on their own tile).
Function score = 100 * (passes + manual points) / (checks + assessed manual items).
   python3 build_nist_dashboard.py"""
import json

PROM = {"type": "prometheus", "uid": "PBFA97CFB590B2093"}
FUNCS = [("GV", "Govern"), ("ID", "Identify"), ("PR", "Protect"), ("DE", "Detect"), ("RS", "Respond"), ("RC", "Recover")]
FN = dict(FUNCS)


def z(e): return f'(({e}) or vector(0))'                 # missing series = 0 (count of bad things)
def fresh(prefix, secs=86400): return f'(time() - max({prefix}_collector_last_run_timestamp) < {secs})'


# ---------------------------------------------------------------- data feeds (a check fails if its feed is not reporting)
G = {
    "laptops": '(count(laptop_devices) > 0)',
    "servers": '(count(server_required_agent) > 0)',
    "nessus": fresh("nessus"), "ms": fresh("ms_security"), "tv1": fresh("tv1"), "ems": fresh("ems"),
    "heimdal": fresh("heimdal", 3 * 3600), "veeam": fresh("veeam"), "aksbackup": fresh("aks_backup"),
    "uptime": fresh("uptimerobot"), "fortigate": '(count(fortigate_info) > 0)',
    "logins": '(count(login_section_ok{job="logins"} == 1) > 0)', "addc": '(count(up{job="ad-dc"} == 1) > 0)',
    "mfa": '(max(secextra_section_ok{section="mfa"}) == 1)', "roles": '(max(secextra_section_ok{section="roles"}) == 1)',
    "blackbox": '(count(probe_success{job=~".*blackbox.*"}) > 0)', "health": '(time() - max(cabi_health_last_run_timestamp_seconds) < 86400)',
    "always": 'vector(1)',
}
L = {"laptops": "/d/cabi-laptops", "servers": "/d/cabi-servers111", "nessus": "/d/cabi-nessus", "kev": "/d/cabi-kev", "ms": "/d/cabi-ms-security",
     "tv1": "/d/cabi-tv1", "ems": "/d/cabi-forticlient", "logins": "/d/cabi-failed-logins", "heimdal": "/d/cabi-heimdal",
     "network": "/d/cabi-network-hq", "backups": "/d/cabi-backups", "uptime": "/d/cabi-uptimerobot", "soc": "/d/cabi-soc",
     "ce": "/d/cabi-cyber-essentials", "creds": "/d/cabi-entra-credentials"}

# security feeds that must keep reporting (PR.PS-04): collector prefix, name
FEEDS = [("ms_security", "Microsoft"), ("tv1", "Trend Vision One"), ("ems", "FortiClient EMS"), ("faz", "FortiAnalyzer"),
         ("nessus", "Nessus"), ("heimdal", "Heimdal"), ("esg", "Libraesva"), ("secextra", "Entra extras"), ("veeam", "Veeam")]
FEEDS_STALE = ' + '.join(f'((time() - max({p}_collector_last_run_timestamp) > bool 86400) or vector(1))' for p, _ in FEEDS)

FW_BAD = z(r'count(fortigate_info{version=~"v?(5|6)\\..*|v?7\\.[02]\\..*"})') + ' + ' + z('count(fortigate_switch_end_of_support_timestamp < time())')

# ---------------------------------------------------------------- automated checks
# (function, CSF id, check, value expr, op, target, feed, link, unit, what it means / what to do)
C = [
    # GOVERN
    ("GV", "GV.RR-02", "Global Administrators", 'max(secextra_role_members{role="Global Administrator"})', "<=", 4, "roles", "ms", "short",
     "People and service principals holding Entra Global Administrator. Microsoft recommends fewer than 5: give admins narrower roles."),
    # IDENTIFY
    ("ID", "ID.AM-01", "Unclassified devices", 'sum(laptop_devices{class="unknown",status="Active"})', "<=", 0, "laptops", "laptops", "short",
     "Active devices the estate could not classify as laptop, desktop or server - the inventory is incomplete until they are."),
    ("ID", "ID.AM-08", "Hosts with unsupported software", z('count(nessus_host_eol_findings > 0)'), "<=", 0, "nessus", "nessus", "short",
     "Hosts where Nessus found end-of-life software. Upgrade, remove or isolate (also a Cyber Essentials fail)."),
    ("ID", "ID.AM-08", "Servers on an unsupported OS", z('max(server_os_compliance{state="Unsupported OS"})'), "<=", 0, "servers", "servers", "short",
     "Servers past vendor end of support (e.g. Windows Server 2016 from 12 Jan 2027)."),
    ("ID", "ID.RA-01", "Critical vulnerabilities (Nessus)", z('sum(nessus_host_findings{severity="critical"})'), "<=", 0, "nessus", "nessus", "short",
     "Critical findings in the latest Nessus scans (VLAN 4 and 5)."),
    ("ID", "ID.RA-02", "Hosts with known-exploited vulns", z('count(nessus_host_kev_findings > 0)'), "<=", 0, "nessus", "kev", "short",
     "Hosts with vulnerabilities on the CISA Known Exploited Vulnerabilities list - fix these first."),
    ("ID", "ID.RA-05", "EOL + exploited hosts", z('count(count by (host) (nessus_finding{kev="1"}) and on (host) count by (host) (nessus_finding{eol="1"}))'),
     "<=", 0, "nessus", "nessus", "short", "Hosts with end-of-life software AND known-exploited vulnerabilities - the highest-risk combination."),
    ("ID", "ID.RA-05", "Defender exposure score", 'max(ms_mde_exposure_score)', "<=", 30, "ms", "ms", "short",
     "Defender for Endpoint exposure score (lower is better). Target 30 or below."),
    ("ID", "ID.IM-01", "Microsoft Secure Score", 'max(ms_secure_score_percent)', ">=", 70, "ms", "ms", "percent",
     "Secure Score as % of maximum. Its recommended actions are the improvement list. Target 70%+."),
    # PROTECT
    ("PR", "PR.AA-01", "MFA registered (members)", '100 * max(secextra_users_mfa_registered) / max(secextra_users{type="member"})', ">=", 98, "mfa", "ms", "percent",
     "% of Entra member accounts with MFA registered. Cyber Essentials v3.3 fails if any cloud service user lacks MFA."),
    ("PR", "PR.AA-01", "Admins without MFA", 'max(secextra_admins_without_mfa)', "<=", 0, "mfa", "ms", "short",
     "Entra admin accounts with no MFA method registered."),
    ("PR", "PR.AA-05", "Leavers still with a laptop", z('max(laptop_issue_devices{issue=~"User.s AD account disabled.*"})'), "<=", 0, "laptops", "laptops", "short",
     "Laptops whose user's AD account is disabled - recover the device."),
    ("PR", "PR.PS-01", "Intune compliance", '100 * sum(ms_intune_devices{compliance="compliant"}) / sum(ms_intune_devices)', ">=", 95, "ms", "ms", "percent",
     "% of Intune-managed devices compliant with policy."),
    ("PR", "PR.PS-02", "Patch compliance (Heimdal)", '100 * sum(heimdal_endpoints_compliant) / sum(heimdal_endpoints_active)', ">=", 98, "heimdal", "heimdal", "percent",
     "% of active Heimdal endpoints fully patched. Target 98%."),
    ("PR", "PR.PS-02", "Servers: updates over 14 days", z('max(server_os_compliance{state="Updates over 14 days"})'), "<=", 0, "servers", "servers", "short",
     "Servers missing critical/important updates for over 14 days (Cyber Essentials automatic fail)."),
    ("PR", "PR.PS-02", "Laptops unsupported / 2+ months behind",
     z(r'sum(laptop_os_compliance{state=~"Windows 10|Feature update out of support|Cumulative updates 2\\+ months behind"})'), "<=", 0, "laptops", "laptops", "short",
     "Laptops on Windows 10, an out-of-support feature update, or 2+ months behind on patches."),
    ("PR", "PR.PS-02", "Unsupported firewall / switch firmware", FW_BAD, "<=", 0, "fortigate", "network", "short",
     "FortiGates on FortiOS 6.x / 7.0 / 7.2, plus FortiSwitches past end of support."),
    ("PR", "PR.PS-04", "Security feeds not reporting", FEEDS_STALE, "<=", 0, "always", "soc", "short",
     "Security log/data feeds with no successful collector run in 24 hours: " + ", ".join(n for _, n in FEEDS) + ". A dead feed means blind spots."),
    ("PR", "PR.DS-02", "TLS certificates expiring < 14 days",
     z('count((probe_ssl_earliest_cert_expiry{job=~".*blackbox.*"} - time()) / 86400 < 14 and (probe_ssl_earliest_cert_expiry{job=~".*blackbox.*"} - time()) / 86400 > -7)'),
     "<=", 0, "blackbox", None, "short", "Monitored websites whose certificate expires within 14 days (or expired in the last 7)."),
    ("PR", "PR.DS-11", "Veeam jobs failed on last run", z('count(max by (server, job_name, type) (veeam_job_last_result) == 2)'), "<=", 0, "veeam", "backups", "short",
     "Veeam jobs whose last run failed."),
    ("PR", "PR.DS-11", "AKS backups failed", z('count(max by (vault, instance, datasource) (aks_backup_last_job_result) == 2)'), "<=", 0, "aksbackup", "backups", "short",
     "AKS backup instances whose last job failed."),
    ("PR", "PR.DS-11", "etcd backup age (hours)", 'max(cabi_health_etcd_backup_age_seconds) / 3600', "<=", 26, "health", None, "short",
     "Age of the newest on-prem Kubernetes etcd snapshot. Must be under 26 hours."),
    ("PR", "PR.IR-03", "Services below 97% uptime (30d)",
     z('count(max by (account, id) (uptimerobot_monitor_uptime_ratio{period="30d"}) < 97 unless on (account, id) max by (account, id) (uptimerobot_monitor_paused) == 1)'),
     "<=", 0, "uptime", "uptime", "short", "UptimeRobot monitors under the 97% monthly availability target."),
    ("PR", "PR.IR-04", "Backup repositories < 10% free",
     z('count(100 * max by (repo) (veeam_repo_free_bytes) / max by (repo) (veeam_repo_capacity_bytes) < 10)'), "<=", 0, "veeam", "backups", "short",
     "Veeam repositories almost full - backups fail when they fill."),
    # DETECT
    ("DE", "DE.CM-09", "Laptops missing Trend XDR", z('max(laptop_required_agent{agent="Trend",state="missing"})'), "<=", 0, "laptops", "laptops", "short",
     "Laptops in use not reporting to Trend Vision One."),
    ("DE", "DE.CM-09", "Servers missing Trend XDR", z('max(server_required_agent{agent="Trend",state="missing"})'), "<=", 0, "servers", "servers", "short",
     "Servers in use not reporting to Trend Vision One."),
    ("DE", "DE.CM-09", "FortiClient AV / real-time off",
     z('max(ems_problem_endpoints{problem="AV off"})') + ' + ' + z('max(ems_problem_endpoints{problem="Real-time protection off"})'), "<=", 0, "ems", "ems", "short",
     "FortiClient endpoints with antivirus or real-time protection switched off."),
    ("DE", "DE.CM-09", "Trend endpoints with problems", z('max(tv1_endpoints_with_problems)'), "<=", 10, "tv1", "tv1", "short",
     "Trend endpoints with sensor disconnected, protection off or out of date. Target 10 or fewer."),
    ("DE", "DE.CM-09", "High-risk machines (Defender)", z('sum(ms_mde_machines_by_risk{risk="high"})'), "<=", 0, "ms", "ms", "short",
     "Machines Defender for Endpoint rates high risk."),
    ("DE", "DE.CM-03", "Entra risky users", z('max(ms_risky_users_total)'), "<=", 0, "ms", "ms", "short",
     "Users Entra ID Protection marks at risk or confirmed compromised."),
    ("DE", "DE.CM-03", "Password-spray IPs (24h)", z('count(login_ip_distinct_users_24h{job="logins",source="Entra ID"} >= 10)'), "<=", 0, "logins", "logins", "short",
     "IPs that tried 10+ different Entra ID accounts in 24 hours."),
    ("DE", "DE.CM-03", "Firewall admin login failures (24h)", z('sum(login_failures_24h{job="logins",source="FortiGate",category="Firewall admin login"})'),
     "<=", 3, "logins", "logins", "short", "Failed admin logins to the FortiGates. A few typos are normal; more means someone is trying."),
    # RESPOND
    ("RS", "RS.MA-02", "Defender high incidents open > 24h",
     z('count(time() - ms_incident_open_created_timestamp{severity=~"(?i)high|critical"} > 86400)'), "<=", 0, "ms", "soc", "short",
     "High/critical Defender XDR incidents open for more than a day - triage and close or assign."),
    ("RS", "RS.MA-02", "Trend high alerts open > 24h",
     z('count(time() - tv1_alert{status="Open",severity=~"(?i)high|critical"} > 86400)'), "<=", 0, "tv1", "soc", "short",
     "High/critical Trend Workbench alerts open for more than a day."),
    ("RS", "RS.MA-02", "Critical security alerts firing > 4h",
     z('count(time() - ALERTS_FOR_STATE{team="security",severity="critical"} > 14400)'), "<=", 0, "always", "soc", "short",
     "CABI critical security alert rules that have been firing for more than 4 hours."),
    # RECOVER
    ("RC", "RC.RP-03", "Veeam jobs with no success in 48h",
     z('count(time() - max by (server, job_name, type) (veeam_job_last_success_timestamp{type=~"Backup|EndpointBackup"}) > 172800)'), "<=", 0, "veeam", "backups", "short",
     "Backup jobs with no good restore point in 48 hours."),
    ("RC", "RC.RP-03", "AKS backups with no success in 48h",
     z('count(time() - max by (vault, instance, datasource) (aks_backup_last_success_timestamp) > 172800)'), "<=", 0, "aksbackup", "backups", "short",
     "AKS backup instances with no completed backup in 48 hours."),
    ("RC", "RC.RP-03", "AKS backup instances not protected", z('count(max by (vault, instance, datasource) (aks_backup_instance_protected) == 0)'),
     "<=", 0, "aksbackup", "backups", "short", "Backup instances whose protection is stopped or in error - no new restore points."),
]


def pass_expr(v, op, t, gate):
    cmp = '<= bool' if op == '<=' else '>= bool'
    return f'(({v}) {cmp} {t} and on () {G[gate]}) or vector(0)'


# ---------------------------------------------------------------- recording rules + alerts (YAML written by hand: expressions as literal blocks)
def q(s): return json.dumps(s, ensure_ascii=False)


def rule_record(name, expr, labels):
    out = [f'        - record: {name}', '          expr: |-'] + [f'            {l}' for l in expr.split('\n')]
    out.append('          labels:')
    out += [f'            {k}: {q(v)}' for k, v in labels.items()]
    return out


def score(fn_filter):
    f = f'{{function="{fn_filter}"}}' if fn_filter else ''
    return (f'100 * (\n  (sum(cabi:nist_check_pass{f}) or vector(0)) + (sum(nist_attestation_score{f}) or vector(0))\n) / (\n'
            f'  (count(cabi:nist_check_pass{f}) or vector(0)) + (count(nist_attestation_score{f}) or vector(0))\n)')


Y = ['# NIST CSF 2.0 profile - generated by build_nist_dashboard.py, do not edit by hand.',
     '# kubectl apply -f nist-rules.yaml', 'apiVersion: monitoring.coreos.com/v1', 'kind: PrometheusRule', 'metadata:',
     '  name: cabi-nist-csf', '  namespace: monitoring', '  labels:', '    release: prom-stack', 'spec:', '  groups:',
     '    - name: cabi.nist-csf', '      interval: 5m', '      rules:']
for fn, cid, name, v, op, t, gate, link, unit, desc in C:
    Y += rule_record('cabi:nist_check_pass', pass_expr(v, op, t, gate), {"function": fn, "id": cid, "check": name})
for fn, _ in FUNCS:
    Y += rule_record('cabi:nist_function_score', score(fn), {"function": fn})
Y += rule_record('cabi:nist_function_score', score(None), {"function": "ALL"})
Y += ['    - name: cabi.nist-csf-alerts', '      rules:',
      '        - alert: NistCollectorDown',
      '          expr: time() - max(nist_collector_last_run_timestamp) > 10800 or max(nist_up) == 0',
      '          for: 30m', '          labels: {severity: warning}', '          annotations:',
      '            summary: "Grafana is not getting the NIST CSF manual attestations"',
      '            description: "kubectl -n monitoring get jobs | grep nist, then kubectl -n monitoring logs job/<name>. The CSV is ConfigMap nist-attestations."',
      '        - alert: NistAttestationReviewOverdue',
      '          expr: max by (id, item, owner) (nist_attestation_overdue) == 1',
      '          for: 1h', '          labels: {severity: info, team: security}', '          annotations:',
      '            summary: "NIST CSF {{ $labels.id }} review overdue: {{ $labels.item }} (owner {{ $labels.owner }})"',
      '            description: "Review the item, update last_reviewed in nist-attestations.csv and re-run install-nist.sh. /d/cabi-hub-soc?dtab=nist-csf"']
open('nist-rules.yaml', 'w').write('\n'.join(Y) + '\n')

# ---------------------------------------------------------------- dashboard
P, NID, Yp = [], [0], [0]


def nid():
    NID[0] += 1
    return NID[0]


def place(w, h):
    """Simple left-to-right packing in a 24-wide grid."""
    x, y, rowh = place.x, Yp[0], place.rowh
    if x + w > 24: x, y, rowh = 0, y + rowh, 0
    place.x, place.rowh, Yp[0] = x + w, max(rowh, h), y
    return {"x": x, "y": y, "w": w, "h": h}


place.x, place.rowh = 0, 0


def newline():
    Yp[0] += place.rowh; place.x, place.rowh = 0, 0


def row(title, collapsed=False, panels=None):
    newline()
    P.append({"id": nid(), "type": "row", "title": title, "collapsed": collapsed, "gridPos": {"x": 0, "y": Yp[0], "w": 24, "h": 1}, "panels": panels or []})
    Yp[0] += 1


def steps(*pairs): return [{"color": c, "value": v} for v, c in zip(pairs[0::2], pairs[1::2])]


def tile(name, expr, st, desc, link=None, unit="short", novalue="0", w=3, decimals=0, mappings=None):
    P.append({"id": nid(), "type": "stat", "title": "", "description": desc, "datasource": PROM, "gridPos": place(w, 4),
              "targets": [{"refId": "A", "datasource": PROM, "expr": expr, "instant": True, "legendFormat": name}],
              "fieldConfig": {"defaults": {"unit": unit, "decimals": decimals, "noValue": novalue, "mappings": mappings or [], "color": {"mode": "thresholds"},
                                           "thresholds": {"mode": "absolute", "steps": st},
                                           **({"links": [{"title": "Open", "url": link, "oneClick": True}]} if link else {})}, "overrides": []},
              "options": {"colorMode": "background", "graphMode": "none", "textMode": "value_and_name", "justifyMode": "center",
                          "reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False}}})


def text(md, h=4):
    P.append({"id": nid(), "type": "text", "title": "", "gridPos": place(24, h), "options": {"mode": "markdown", "content": md}})


SCORE_ST = steps(None, "red", 60, "orange", 85, "green")
STATE_MAP = [{"type": "value", "options": {
    "met": {"text": "Met", "color": "green", "index": 0}, "partial": {"text": "Partial", "color": "orange", "index": 1},
    "not met": {"text": "Not met", "color": "red", "index": 2}, "review overdue": {"text": "Review overdue", "color": "red", "index": 3},
    "not assessed": {"text": "Not assessed", "color": "text", "index": 4}, "n/a": {"text": "N/A", "color": "text", "index": 5}}}]


def manual_table(title, flt, desc):
    P.append({"id": nid(), "type": "table", "title": title, "description": desc, "datasource": PROM, "gridPos": place(24, 8),
              "targets": [{"refId": "A", "datasource": PROM, "expr": f'max by (id, function, item, owner, state, last_reviewed, due, evidence) (nist_attestation_info{flt})',
                           "instant": True, "format": "table"}],
              "transformations": [{"id": "filterFieldsByName", "options": {"include": {"names": ["id", "item", "owner", "state", "last_reviewed", "due", "evidence"]}}},
                                  {"id": "organize", "options": {"renameByName": {"id": "CSF", "item": "What we must be able to show", "owner": "Owner", "state": "Status",
                                                                                  "last_reviewed": "Last reviewed", "due": "Review due", "evidence": "Evidence / where"},
                                                                 "indexByName": {"id": 0, "item": 1, "owner": 2, "state": 3, "last_reviewed": 4, "due": 5, "evidence": 6}}}],
              "options": {"showHeader": True, "cellHeight": "sm", "sortBy": [{"displayName": "CSF", "desc": False}], "footer": {"show": False}},
              "fieldConfig": {"defaults": {"custom": {"align": "left", "filterable": True}, "noValue": "No manual items - is the nist collector running?"},
                              "overrides": [{"matcher": {"id": "byName", "options": "Status"}, "properties": [
                                  {"id": "custom.cellOptions", "value": {"type": "color-background", "mode": "basic"}}, {"id": "mappings", "value": STATE_MAP},
                                  {"id": "custom.width", "value": 130}]},
                                  {"matcher": {"id": "byName", "options": "CSF"}, "properties": [{"id": "custom.width", "value": 90}]},
                                  {"matcher": {"id": "byName", "options": "Owner"}, "properties": [{"id": "custom.width", "value": 130}]}]}})


INTRO = {
    "GV": "Organisational context, risk strategy, roles, policy, oversight and supply-chain risk. Mostly evidenced by documents and decisions - see the manual items.",
    "ID": "Know what we have (assets, software lifecycle) and the risks to it (vulnerabilities, known-exploited, exposure).",
    "PR": "Safeguards: identity and MFA, patching and supported platforms, data protection and backups, resilience and capacity.",
    "DE": "Find attacks and anomalies: EDR/AV coverage on every device, and monitoring of identities and admin access.",
    "RS": "Act on detected incidents: triage within a day, nothing critical left firing.",
    "RC": "Restore normal operations: good restore points exist, and restores are tested.",
}

# ---- overview
row("Overview - CSF 2.0 score by function")
text("""NIST **Cybersecurity Framework 2.0** profile for CABI, scored from data Grafana already collects plus manual items the security team attests to.
Each **function score** = % of its checks passing (automated checks below, plus manual items: met = 1, partial = 0.5). A check **fails if its data feed has stopped**, because we can no longer evidence it.
Targets: green 85%+, amber 60-85%, red under 60%. CSF is a self-assessed framework, not a certification - use it alongside [Cyber Essentials Plus](/d/cabi-cyber-essentials), which is.""", h=4)
newline()
tile("Overall", 'max(cabi:nist_function_score{function="ALL"})', SCORE_ST, "All automated checks and assessed manual items together.", unit="percent", novalue="-")
for fn, name in FUNCS:
    tile(f"{name} ({fn})", f'max(cabi:nist_function_score{{function="{fn}"}})', SCORE_ST,
         f"{name}: % of automated checks passing plus assessed manual items. {INTRO[fn]}", unit="percent", novalue="-")
tile("Manual items not assessed", z('max(nist_attestations{state="not assessed"})'), steps(None, "green", 1, "orange"),
     "Manual items nobody has assessed yet - they are left out of the scores until they are. Fill them in in nist-attestations.csv.", novalue="-")
newline()
P.append({"id": nid(), "type": "timeseries", "title": "Score by function over time", "datasource": PROM, "gridPos": place(24, 8),
          "description": "Function scores over time. A drop shows when a control slipped (or a feed stopped).",
          "targets": [{"refId": "A", "datasource": PROM, "expr": 'cabi:nist_function_score', "legendFormat": "{{function}}", "instant": False, "range": True}],
          "fieldConfig": {"defaults": {"unit": "percent", "min": 0, "max": 100, "custom": {"fillOpacity": 0, "lineWidth": 2, "showPoints": "never"}}, "overrides": []},
          "options": {"legend": {"displayMode": "table", "placement": "right", "calcs": ["lastNotNull"]}, "tooltip": {"mode": "multi", "sort": "desc"}}})

# ---- one section per function
for fn, name in FUNCS:
    row(f"{name} ({fn})")
    text(f"**{name}** - {INTRO[fn]}", h=4)
    newline()
    for f2, cid, cname, v, op, t, gate, link, unit, desc in C:
        if f2 != fn: continue
        st = steps(None, "green", t + (0.5 if unit == "percent" else 1), "red") if op == "<=" else steps(None, "red", t, "green")
        tile(f"{cid} {cname}", v, st, f"{cid}: {desc} Pass when {'at most' if op == '<=' else 'at least'} {t}{'%' if unit == 'percent' else ''}"
             f" and the feed is reporting.", link=L.get(link) if link else None, unit=unit, novalue="-" if unit == "percent" else "0")
    newline()
    manual_table(f"{name} - manual items", f'{{function="{fn}"}}',
                 f"Things the {name} function needs that Grafana cannot measure. Update nist-attestations.csv (status, last_reviewed) and re-run install-nist.sh.")

# ---- register and help
row("Manual attestation register")
tile("Met", z('max(nist_attestations{state="met"})'), steps(None, "green"), "Manual items assessed as met and within their review date.", novalue="0")
tile("Partial", z('max(nist_attestations{state="partial"})'), steps(None, "orange"), "Manual items partly in place.", novalue="0")
tile("Not met", z('max(nist_attestations{state="not met"})'), steps(None, "green", 1, "red"), "Manual items assessed as not in place.", novalue="0")
tile("Review overdue", z('max(nist_attestations{state="review overdue"})'), steps(None, "green", 1, "red"),
     "Items past their review date - they score 0 until re-reviewed.", novalue="0")
tile("Collector last run", 'time() - max(nist_collector_last_run_timestamp)', steps(None, "green", 10800, "red"),
     "How long ago the nist collector pushed the CSV (hourly).", unit="s", novalue="never")
newline()
manual_table("All manual items", '', "Every manual CSF item, its owner, status and review dates.")

HELP_MD = """**Scores.** Every automated check is a Prometheus recording rule (`cabi:nist_check_pass`, 1 = pass) - see `nist-rules.yaml`. It passes when the value meets its target **and** its collector has reported recently. Function scores (`cabi:nist_function_score`) add the manual items: met = 1, partial = 0.5, not met / review overdue = 0; *not assessed* and *n/a* are left out.

**Updating manual items.** Edit `C:\\scripts\\NIST\\nist-attestations.csv` (columns: id, function, item, owner, status, last_reviewed YYYY-MM-DD, review_every_days, evidence; status = met | partial | not_met | not_assessed | n/a), copy it to the master and run `./install-nist.sh`. The collector re-reads it hourly.

**Adding a check.** Add a line to `C` in `build_nist_dashboard.py`, run it, then apply `nist-rules.yaml` and re-import the dashboard (see HOW-TO-CHANGE-A-DASHBOARD.md).

**Mapping.** IDs are CSF 2.0 subcategories (e.g. PR.AA-01 = identities and credentials managed). The mapping is CABI's own judgement of the best-fitting subcategory, not an official crosswalk."""
row("How to read this tab", collapsed=True, panels=[{"id": nid(), "type": "text", "title": "", "gridPos": {"x": 0, "y": Yp[0], "w": 24, "h": 9},
                                                     "options": {"mode": "markdown", "content": HELP_MD}}])

dash = {"uid": "cabi-nist-csf", "title": "NIST CSF 2.0 profile", "tags": ["security", "cabi", "compliance", "nist"],
        "timezone": "browser", "schemaVersion": 39, "version": 1, "editable": True, "refresh": "30m", "time": {"from": "now-30d", "to": "now"},
        "links": [{"title": "SOC", "url": "/d/cabi-soc", "type": "link"}, {"title": "Cyber Essentials Plus", "url": "/d/cabi-cyber-essentials", "type": "link"}],
        "templating": {"list": []}, "annotations": {"list": []}, "panels": P}
json.dump(dash, open('nist-csf-dashboard.json', 'w'), indent=2, ensure_ascii=False)
print(len(P), 'panels written to nist-csf-dashboard.json;', len(C), 'automated checks written to nist-rules.yaml')

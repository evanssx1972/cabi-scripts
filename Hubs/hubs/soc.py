"""SOC hub - security operations. Audience: security team (folder '5. SOC')."""
from cabi_dash import Hub, Section, tile, table, chart, steps, LO, HI

SHORT = {"alerts": "Alerts", "identity": "Identity", "internet": "Exposure", "endpoints": "Endpoints", "vulnerabilities": "Vulnerabilities",
         "patching": "Patching & CE", "email": "Email & apps", "changes": "Changes & feeds"}
def short(t):                       # "1. Alerts and incidents - work these first" -> "Alerts"
    base = t.split(" - ")[0].split(". ", 1)[-1].strip()
    return next((v for k, v in SHORT.items() if base.lower().startswith(k)), base)

HUB = Hub("cabi-hub-soc", "SOC - security operations", folder="5. SOC", time="now-7d", refresh="1m", tags=["soc", "security-hub"],
          description="Security operations hub: overview first, then one tab per area. Built by publish_hubs.py - do not edit in Grafana.")
HUB.annotate("firewall", "meraki", "security")
HUB.subtabs_from("Overview", "cabi-soc", rename=short, drop="CABI SOC")
HUB.tab_from("Microsoft", "cabi-ms-security")
HUB.tab_from("Endpoints", "cabi-tv1", "cabi-forticlient", names={"cabi-tv1": "Trend", "cabi-forticlient": "FortiClient"})
nt = HUB.tab_from("Network threats", "cabi-fortianalyzer", "cabi-security-map", names={"cabi-fortianalyzer": "FortiAnalyzer", "cabi-security-map": "Security map"})

# ---- Cisco Meraki sites (MX firewalls at the overseas offices + HQ hub) - native panels from the meraki collector
def _col(name, *props): return {"matcher": {"id": "byName", "options": name}, "properties": list(props)}
_BG = lambda m: [{"id": "mappings", "value": [{"type": "value", "options": {k: {"text": t, "color": c, "index": i}}} for i, (k, t, c) in enumerate(m)]},
                 {"id": "custom.cellOptions", "value": {"type": "color-background"}}]
_WHEN = lambda n: _col(n, {"id": "unit", "value": "dateTimeFromNow"})
nt.sections[0:0] = [
    Section("Meraki sites - threats and protection", [
        tile("IPS alerts (24h)", 'sum(meraki_security_events_24h{type=~"(?i)ids.*"}) or vector(0)', steps(None, "blue"),
             "Intrusion detection / prevention alerts from the Meraki MX firewalls at the sites in the last 24 hours."),
        tile("IPS alerts not blocked", 'sum(meraki_security_events_24h{type=~"(?i)ids.*",blocked="false",priority=~"high|medium"}) or vector(0)', LO(1, 1),
             "High / medium IPS alerts the MX only logged (detection mode, or a rule set to alert). Check the source and the client."),
        tile("Malware detected (24h)", 'sum(meraki_security_events_24h{disposition=~"(?i)malicious"}) or vector(0)', LO(1, 1),
             "Files the MX malware scanning (AMP) judged malicious in the last 24 hours, blocked or not."),
        tile("Sites not preventing", "count(meraki_ips_mode < 1) or vector(0)", LO(1, 1),
             "Sites whose IPS is in detection-only mode or off - attacks are logged but not stopped. Set Security & SD-WAN > Threat protection to Prevention."),
        tile("Malware scanning off", "count(meraki_malware_protection == 0) or vector(0)", LO(1, 1),
             "Sites with Advanced Malware Protection disabled (or not licensed)."),
        tile("Open to the internet", "count(meraki_inbound_exposure == 1) or vector(0)", LO(1, 3),
             "Port forwards / 1:1 NAT rules on the site MXs that accept connections from ANY internet address. Each should be justified - or limited to known IPs."),
        tile("Admins without 2FA", "max(meraki_admins_without_2fa)", LO(1, 1),
             "Meraki dashboard administrators without two-factor sign-in. Turn on 'Force users to set up two-factor' in Organization > Settings.", novalue="-"),
        tile("Licence days left", "(min(meraki_license_expiry_timestamp) - time()) / 86400", HI(90, 30),
             "Days until the Meraki licence (including Advanced Security) expires. When it lapses the MXs stop forwarding traffic.", novalue="-")]),
    Section("Meraki sites - latest threats", [
        table("Latest IPS and malware events", ["meraki_security_event_timestamp * 1000"],
              [("Value", "When"), ("network", "Site"), ("type", "Type"), ("priority", "Priority"), ("blocked", "Blocked"), ("what", "What"),
               ("src", "Source"), ("dst", "Destination"), ("client", "Client")],
              "The latest 100 IDS/IPS alerts and malware detections from the site MXs (24h). Priority high = a known exploit or malware signature.",
              sort=[{"displayName": "When", "desc": True}],
              overrides=[_WHEN("When"), _col("Blocked", *_BG([("true", "Blocked", "green"), ("false", "NOT blocked", "red")])),
                         _col("Priority", *_BG([("high", "High", "red"), ("medium", "Medium", "orange"), ("low", "Low", "blue")]))]),
        chart("Threat events per site", [("sum by (network) (meraki_security_events_24h)", "{{network}}")],
              "IPS and malware events per site, rolling 24-hour count. A step up at one site is worth a look.")]),
    Section("Meraki sites - exposure, settings and changes", [
        table("Open to the internet", ["meraki_inbound_exposure"],
              [("network", "Site"), ("kind", "Type"), ("name", "Rule"), ("public", "Public side"), ("lan", "Goes to"), ("allowed", "Allowed from")],
              "Every inbound port forward and 1:1 NAT rule on the site MXs. 'any' = the whole internet can reach it.",
              overrides=[_col("Allowed from", {"id": "custom.cellOptions", "value": {"type": "color-text"}},
                              {"id": "mappings", "value": [{"type": "regex", "options": {"pattern": "(?i).*any.*", "result": {"color": "red", "index": 0}}}]})],
              novalue="Nothing open to the internet"),
        table("Protection settings per site", ["max by (network, mode, ruleset) (meraki_ips_mode)", "max by (network) (meraki_malware_protection)",
                                               "max by (network, current, latest_stable) (meraki_firmware_info)", "max by (network) (meraki_firmware_update_available)"],
              [("network", "Site"), ("mode", "IPS mode"), ("ruleset", "IPS rule set"), ("Value #B", "Malware scanning"), ("current", "MX firmware"),
               ("latest_stable", "Latest stable"), ("Value #D", "Update waiting")],
              "IPS should be 'prevention', malware scanning on, and firmware on the latest stable release.",
              overrides=[_col("IPS mode", *_BG([("prevention", "Prevention", "green"), ("detection", "Detection only", "orange"), ("disabled", "OFF", "red")])),
                         _col("Malware scanning", *_BG([("1", "On", "green"), ("0", "OFF", "red")])),
                         _col("Update waiting", *_BG([("0", "Up to date", "green"), ("1", "Update waiting", "orange")]))]),
        table("Meraki dashboard changes (24h)", ["meraki_config_change_timestamp * 1000"],
              [("Value", "When"), ("admin", "Changed by"), ("network", "Site"), ("page", "Page"), ("label", "Setting"), ("old", "Was"), ("new", "Now")],
              "Every change made in the Meraki dashboard in the last 24 hours, and who made it.",
              sort=[{"displayName": "When", "desc": True}], overrides=[_WHEN("When")], novalue="No changes in the last 24 hours"),
        table("Meraki dashboard admins", ["meraki_admin_last_active_timestamp * 1000"],
              [("name", "Admin"), ("email", "Email"), ("access", "Access"), ("twofa", "2FA"), ("api_key", "API key"), ("status", "Status"), ("Value", "Last active")],
              "Who can change the site firewalls. Remove admins who have left or not signed in for months; everyone should have 2FA.",
              sort=[{"displayName": "2FA", "desc": False}],
              overrides=[_WHEN("Last active"), _col("2FA", *_BG([("yes", "Yes", "green"), ("NO", "NO", "red")]))])]),
]
HUB.tab_from("Vulnerabilities", "cabi-nessus", "cabi-kev", names={"cabi-nessus": "Nessus", "cabi-kev": "Known exploited (KEV)"})
HUB.tab_from("Identity", "cabi-failed-logins", "cabi-entra-credentials", names={"cabi-failed-logins": "Failed logins", "cabi-entra-credentials": "Entra app credentials"})
em = HUB.tab_from("Email", "cabi-email-security", names={"cabi-email-security": "Email security"})

# ---- PowerDMARC: who sends mail as CABI's domains, and whether it passes DMARC (last 7 days)
_POL = [("2", "reject", "green"), ("1", "quarantine", "green"), ("0", "none - spoofable", "red"), ("-1", "NO RECORD", "red")]
em.sections[0:0] = [
    Section("DMARC - domains (PowerDMARC, last 7 days)", [
        tile("Domains", "max(powerdmarc_domains)", steps(None, "blue"), "Domains monitored in PowerDMARC.", novalue="-"),
        tile("Mail passing DMARC", "100 * sum(powerdmarc_dmarc_pass) / sum(powerdmarc_volume_total)", HI(98, 95),
             "Share of all mail sent as CABI domains (7 days) that passed DMARC. Below 98%: a sender is misconfigured or someone is spoofing.",
             unit="percent", decimals=1, novalue="-"),
        tile("Failed mail (7 days)", 'sum(powerdmarc_volume{status="failed"}) or vector(0)', LO(100, 1000),
             "Messages claiming to be from CABI domains that failed DMARC - misconfigured services and spoofing attempts."),
        tile("Sources failing", 'count(powerdmarc_source_dmarc_fail{status="failed"} > 0) or vector(0)', LO(1, 5),
             "Distinct sending sources with DMARC failures. Each is either a CABI service to fix (SPF/DKIM) or an impersonator."),
        tile("Domains not enforcing", "count(powerdmarc_dmarc_policy <= 0) or vector(0)", LO(1, 1),
             "Domains with p=none or no DMARC record - receivers deliver spoofed mail from them. Target: p=reject on every domain."),
        tile("Records not correct", "count(powerdmarc_domain_record_correct == 0) or vector(0)", LO(1, 1),
             "Domains where PowerDMARC reports the DMARC record is not set up correctly."),
        tile("Collector age", "(time() - max(powerdmarc_collector_last_run_timestamp)) / 60", LO(120, 240),
             "Minutes since the PowerDMARC collector last ran (hourly).", unit="m", novalue="not installed")]),
    Section("DMARC - per domain and sending sources", [
        table("Domains", ["max by (domain, p, sp, pct, rua) (powerdmarc_dmarc_policy)", "max by (domain) (powerdmarc_volume_total)",
                          "max by (domain) (powerdmarc_dmarc_pass_percent)", 'max by (domain) (powerdmarc_volume{status="failed"})',
                          "max by (domain) (powerdmarc_domain_record_correct)"],
              [("domain", "Domain"), ("Value #A", "Policy"), ("sp", "Subdomains"), ("pct", "pct"), ("rua", "Reports"), ("Value #B", "Mail (7d)"),
               ("Value #C", "Passing"), ("Value #D", "Failed"), ("Value #E", "Record")],
              "Each domain's published DMARC policy (from DNS) and its last 7 days of mail. Aim: every domain at p=reject with 98%+ passing.",
              sort=[{"displayName": "Mail (7d)", "desc": True}],
              overrides=[_col("Policy", *_BG(_POL)), _col("Passing", {"id": "unit", "value": "percent"}, {"id": "decimals", "value": 1},
                         {"id": "thresholds", "value": {"mode": "absolute", "steps": steps(None, "red", 95, "orange", 98, "green")}},
                         {"id": "color", "value": {"mode": "thresholds"}}, {"id": "custom.cellOptions", "value": {"type": "color-text"}}),
                         _col("Record", *_BG([("1", "OK", "green"), ("0", "NOT correct", "red")]))]),
        table("Sources failing DMARC", ['max by (domain, source) (powerdmarc_source_volume{status="failed"})',
                                        'max by (domain, source) (powerdmarc_source_spf_align_percent{status="failed"})',
                                        'max by (domain, source) (powerdmarc_source_dkim_align_percent{status="failed"})',
                                        'max by (domain, source) (powerdmarc_source_failed_disposition_percent{status="failed",action="none"})'],
              [("domain", "Domain"), ("source", "Sending source"), ("Value #A", "Messages failing (7d)"), ("Value #B", "SPF aligned"),
               ("Value #C", "DKIM aligned"), ("Value #D", "Delivered anyway")],
              "Who sends mail as CABI domains and fails DMARC. A service CABI uses (e.g. a mailing platform, Avanan relaying) needs its SPF/DKIM fixed; "
              "anything else is impersonation. 'Delivered anyway' = share receivers let through (p=none or forwarding).",
              sort=[{"displayName": "Messages failing (7d)", "desc": True}],
              overrides=[_col("SPF aligned", {"id": "unit", "value": "percent"}), _col("DKIM aligned", {"id": "unit", "value": "percent"}),
                         _col("Delivered anyway", {"id": "unit", "value": "percent"})], novalue="No sources failing"),
        table("Top legitimate senders", ['topk(20, max by (domain, source) (powerdmarc_source_volume{status="compliant"}))'],
              [("domain", "Domain"), ("source", "Sending source"), ("Value", "Messages passing (7d)")],
              "The services sending mail as CABI domains that pass DMARC - useful for checking nothing unexpected is on the list.",
              sort=[{"displayName": "Messages passing (7d)", "desc": True}]),
        table("Where failing mail comes from", ["topk(15, sum by (country, code) (powerdmarc_failed_country_volume))"],
              [("country", "Country"), ("code", "Code"), ("Value", "Messages failing (7d)")],
              "Countries that DMARC-failing mail was sent from, all domains.", sort=[{"displayName": "Messages failing (7d)", "desc": True}]),
        table("PowerDMARC audit log", ["powerdmarc_audit_timestamp * 1000"],
              [("Value", "When"), ("user", "User"), ("action", "Action"), ("ip", "From IP"), ("as_user", "As user"), ("detail", "Detail")],
              "Sign-ins and changes in PowerDMARC (last 7 days).", sort=[{"displayName": "When", "desc": True}], overrides=[_WHEN("When")])]),
    Section("DMARC - over time", [
        chart("DMARC pass rate per domain", [("max by (domain) (powerdmarc_dmarc_pass_percent)", "{{domain}}")],
              "Rolling 7-day share of mail passing DMARC, per domain.", unit="percent", lo=None, hi=100),
        chart("Failing mail per domain", [('max by (domain) (powerdmarc_volume{status="failed"})', "{{domain}}")],
              "Rolling 7-day count of DMARC-failing mail per domain. A sudden rise usually means a spoofing campaign or a broken sender.")]),
]
HUB.tab_from("Patching", "cabi-heimdal", names={"cabi-heimdal": "Heimdal patching"})
HUB.tab_from("Cyber Essentials", "cabi-cyber-essentials", names={"cabi-cyber-essentials": "Cyber Essentials"})

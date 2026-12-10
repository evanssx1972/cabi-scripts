#!/usr/bin/env python3
"""Cisco Meraki Dashboard API -> Pushgateway (job="meraki"). Read-only: GET requests only.
Env (file /etc/cabi/meraki.env, Secret meraki-collector-creds):
   MERAKI_API_KEY=<key of a read-only dashboard admin>     optional: MERAKI_ORG_ID=<id> (default: every org the key can see)
   python3 meraki-metrics.py --debug     print the metrics instead of pushing
   python3 meraki-metrics.py --orgs      list the organisations and networks the key can see, then stop
Covers, per network (site): appliance (MX) status, site-to-site VPN peer reachability (Meraki AutoVPN and third-party peers),
VPN latency / loss / jitter between peers, WAN uplink status, uplink loss and latency to the internet, uplink traffic,
VPN subnets and VPN mode (hub / spoke).
Security: IDS/IPS and malware (AMP) events (24h), IPS / malware settings per site, port forwards and 1:1 NAT open to the
internet, MX firmware and pending updates, dashboard admins (2FA, last active), licence expiry, configuration changes (24h). Metric names: meraki_* (see the README block at the end of this file)."""
import json, os, ssl, sys, time, urllib.request, urllib.error, urllib.parse, re
ENVF = os.environ.get("ENVF", os.path.join(os.environ.get("CRED_DIR", "/etc/cabi"), "meraki.env"))
if os.path.exists(ENVF):
    for line in open(ENVF):
        line = line.strip().replace("\r", "")
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1); os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))
KEY = os.environ.get("MERAKI_API_KEY", "")
if not KEY: raise SystemExit("MERAKI_API_KEY is needed (meraki.env)")
BASE = os.environ.get("MERAKI_BASE_URL", "https://api.meraki.com/api/v1").rstrip("/")
PG = os.environ.get("PUSHGATEWAY_URL", "http://pushgateway.monitoring.svc:9091")
DEBUG, ORGS = "--debug" in sys.argv, "--orgs" in sys.argv
CTX = ssl.create_default_context()
OUT, ERR, START = [], [], time.time()

def log(*a): print(time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), *a, file=sys.stderr)

def get(path, params=None, pages=True, quiet=False):
    """GET with Meraki pagination (Link: <...>; rel=next) and 429 back-off. Returns a list/dict, or None on error."""
    url = path if path.startswith("http") else f"{BASE}{path}" + ("?" + urllib.parse.urlencode(params) if params else "")
    items, tries = None, 0
    while url:
        req = urllib.request.Request(url, headers={"Authorization": f"Bearer {KEY}", "Accept": "application/json",
                                                   "User-Agent": "CABI-Grafana-collector/1.0"})
        try:
            with urllib.request.urlopen(req, context=CTX, timeout=60) as r:
                body = json.loads(r.read() or b"null"); link = r.headers.get("Link", "")
        except urllib.error.HTTPError as e:
            if e.code == 429 and tries < 5:
                tries += 1; time.sleep(float(e.headers.get("Retry-After", 2))); continue
            msg = e.read()[:200].decode("utf-8", "replace")
            if e.code == 401: raise SystemExit("Meraki rejected the API key (HTTP 401) - revoked, or API access not enabled for the org?")
            if quiet and e.code in (400, 404): return items      # not supported on this model / licence
            ERR.append(f"{path}: HTTP {e.code}"); log("WARN", path, "HTTP", e.code, msg); return items
        except Exception as e:
            ERR.append(f"{path}: {e}"); log("WARN", path, e); return items
        if isinstance(body, list): items = (items or []) + body
        else: return body
        m = re.search(r'<([^>]+)>;\s*rel=next', link) if pages else None
        url = m.group(1) if m else None
    return items

def esc(v): return str(v).replace("\\", "\\\\").replace("\n", " ").replace('"', '\\"')
def m(name, labels, value):
    if value is None: return
    try: value = float(value)
    except (TypeError, ValueError): return
    lab = ",".join('%s="%s"' % (k, esc(v)) for k, v in labels.items())
    OUT.append("meraki_%s{%s} %s" % (name, lab, ("%d" % value) if value == int(value) else ("%.3f" % value).rstrip("0")))
def avg(xs):
    xs = [float(x) for x in xs if x is not None]
    return sum(xs) / len(xs) if xs else None

orgs = get("/organizations") or []
if os.environ.get("MERAKI_ORG_ID"): orgs = [o for o in orgs if str(o.get("id")) == os.environ["MERAKI_ORG_ID"]]
if not orgs: raise SystemExit("The key can't see any Meraki organisation (or MERAKI_ORG_ID doesn't match)")

for org in orgs:
    oid, oname = org["id"], org.get("name", org["id"])
    nets = {n["id"]: n for n in (get(f"/organizations/{oid}/networks", {"perPage": 1000}) or [])}
    netname = lambda nid: (nets.get(nid) or {}).get("name", nid)
    if ORGS:
        print(f"Organisation {oname}  (MERAKI_ORG_ID={oid})")
        devs = get(f"/organizations/{oid}/devices/statuses", {"perPage": 1000}) or []
        mx = {d.get("networkId"): d for d in devs if d.get("productType") == "appliance"}
        for nid, n in sorted(nets.items(), key=lambda x: x[1].get("name", "")):
            d = mx.get(nid) or {}
            print(f"   {n.get('name', ''):34} {d.get('model', '-'):8} {d.get('status', '-'):9} {d.get('publicIp', '')}")
        continue
    O = {"org": oname}

    # ---- devices: appliances (and anything else) online / alerting / offline / dormant
    for d in get(f"/organizations/{oid}/devices/statuses", {"perPage": 1000}) or []:
        st = d.get("status", "unknown")
        L = {**O, "network": netname(d.get("networkId")), "name": d.get("name") or d.get("serial", ""), "serial": d.get("serial", ""),
             "model": d.get("model", ""), "product": d.get("productType", ""), "public_ip": d.get("publicIp") or "", "status": st}
        m("device_up", L, 1 if st in ("online", "alerting") else 0)
        m("device_alerting", {k: v for k, v in L.items() if k != "status"}, 1 if st == "alerting" else 0)

    # ---- site-to-site VPN: who can reach whom, mode, exported subnets
    for v in get(f"/organizations/{oid}/appliance/vpn/statuses", {"perPage": 300}) or []:
        net = v.get("networkName") or netname(v.get("networkId"))
        m("vpn_mode", {**O, "network": net, "mode": v.get("vpnMode", "")}, 1)
        m("vpn_device_online", {**O, "network": net}, 1 if v.get("deviceStatus") in ("online", "alerting") else 0)
        for s in v.get("exportedSubnets") or []: m("vpn_subnet", {**O, "network": net, "subnet": s.get("subnet", ""), "name": s.get("name", "")}, 1)
        for u in v.get("uplinks") or []: m("vpn_uplink", {**O, "network": net, "interface": u.get("interface", ""), "public_ip": u.get("publicIp") or ""}, 1)
        for p in v.get("merakiVpnPeers") or []:
            m("vpn_peer_reachable", {**O, "network": net, "peer_network": p.get("networkName") or netname(p.get("networkId")),
                                     "type": "meraki", "peer_ip": ""}, 1 if p.get("reachability") == "reachable" else 0)
        for p in v.get("thirdPartyVpnPeers") or []:
            m("vpn_peer_reachable", {**O, "network": net, "peer_network": p.get("name", ""), "type": "thirdparty",
                                     "peer_ip": p.get("publicIp") or ""}, 1 if p.get("reachability") == "reachable" else 0)

    # ---- VPN quality between Meraki peers (last 15 minutes)
    for v in get(f"/organizations/{oid}/appliance/vpn/stats", {"perPage": 300, "timespan": 900}) or []:
        net = v.get("networkName") or netname(v.get("networkId"))
        for p in v.get("merakiVpnPeers") or []:
            L = {**O, "network": net, "peer_network": p.get("networkName") or netname(p.get("networkId"))}
            m("vpn_peer_latency_ms", L, avg(x.get("avgLatencyMs") for x in p.get("latencySummaries") or []))
            m("vpn_peer_loss_percent", L, avg(x.get("avgLossPercentage") for x in p.get("lossPercentageSummaries") or []))
            m("vpn_peer_jitter_ms", L, avg(x.get("avgJitter") for x in p.get("jitterSummaries") or []))
            u = p.get("usageSummary") or {}
            m("vpn_peer_received_kilobytes_15m", L, u.get("receivedInKilobytes")); m("vpn_peer_sent_kilobytes_15m", L, u.get("sentInKilobytes"))

    # ---- WAN uplinks of each appliance: active / ready (standby) / failed / not connected
    for a in get(f"/organizations/{oid}/appliance/uplink/statuses", {"perPage": 1000}) or []:
        net = netname(a.get("networkId")); ha = (a.get("highAvailability") or {})
        for u in a.get("uplinks") or []:
            st = u.get("status", "")
            L = {**O, "network": net, "serial": a.get("serial", ""), "interface": u.get("interface", ""), "status": st,
                 "ip": u.get("ip") or "", "public_ip": u.get("publicIp") or "", "ha_role": ha.get("role") or ""}
            m("uplink_up", L, {"active": 1, "ready": 1, "connecting": 0.5}.get(st, 0))
            m("uplink_active", {k: L[k] for k in ("org", "network", "serial", "interface")}, 1 if st == "active" else 0)

    # ---- uplink loss and latency to the internet (Meraki pings 8.8.8.8 by default), last 5 minutes
    for s in get(f"/organizations/{oid}/devices/uplinksLossAndLatency", {"timespan": 300}) or []:
        L = {**O, "network": netname(s.get("networkId")), "serial": s.get("serial", ""), "interface": s.get("uplink", ""), "target": s.get("ip", "")}
        ts = s.get("timeSeries") or []
        m("uplink_loss_percent", L, avg(x.get("lossPercent") for x in ts)); m("uplink_latency_ms", L, avg(x.get("latencyMs") for x in ts))

    # ---- uplink traffic, last hour (average bits per second)
    for n in get(f"/organizations/{oid}/appliance/uplinks/usage/byNetwork", {"timespan": 3600}) or []:
        for u in n.get("byUplink") or []:
            L = {**O, "network": n.get("name") or netname(n.get("networkId")), "interface": u.get("interface", "")}
            if u.get("received") is not None: m("uplink_in_bps", L, float(u["received"]) * 8 / 3600)
            if u.get("sent") is not None: m("uplink_out_bps", L, float(u["sent"]) * 8 / 3600)

    # ================= security intelligence =================
    import datetime as _dt
    def iso(v):
        try: return _dt.datetime.fromisoformat(str(v).replace("Z", "+00:00")).timestamp()
        except Exception: return None
    mxnets = [n for n in nets.values() if "appliance" in (n.get("productTypes") or [])]
    PRIO = {"1": "high", "2": "medium", "3": "low", "4": "very low"}
    latest = []
    for n in mxnets:
        nid, net = n["id"], n.get("name", n["id"])
        # IDS/IPS alerts and malware (AMP) file scans, last 24 hours
        counts = {}
        for e in get(f"/networks/{nid}/appliance/security/events", {"timespan": 86400, "perPage": 1000, "sortOrder": "descending"}, quiet=True) or []:
            typ = e.get("eventType") or "?"; pr = PRIO.get(str(e.get("priority") or ""), str(e.get("priority") or ""))
            blocked = "true" if e.get("blocked") or str(e.get("action") or "").lower() in ("blocked", "block") else "false"
            disp = str(e.get("disposition") or "")
            k = (typ, pr, blocked, disp); counts[k] = counts.get(k, 0) + 1
            latest.append((iso(e.get("ts")) or 0, {**O, "network": net, "type": typ, "priority": pr, "blocked": blocked, "disposition": disp,
                           "what": (e.get("message") or e.get("classification") or e.get("canonicalName") or e.get("fileType") or "")[:150],
                           "src": e.get("srcIp") or "", "dst": e.get("destIp") or "", "client": e.get("clientName") or e.get("clientMac") or e.get("deviceMac") or ""}))
        for (typ, pr, blocked, disp), c in counts.items():
            m("security_events_24h", {**O, "network": net, "type": typ, "priority": pr, "blocked": blocked, "disposition": disp}, c)
        # protection settings
        ips = get(f"/networks/{nid}/appliance/security/intrusion", pages=False, quiet=True)
        if isinstance(ips, dict):
            mode = ips.get("mode") or "?"
            m("ips_mode", {**O, "network": net, "mode": mode, "ruleset": ips.get("idsRulesets") or ""}, {"prevention": 1, "detection": 0.5}.get(mode, 0))
        mal = get(f"/networks/{nid}/appliance/security/malware", pages=False, quiet=True)
        if isinstance(mal, dict): m("malware_protection", {**O, "network": net}, 1 if mal.get("mode") == "enabled" else 0)
        # what is open to the internet
        for r in ((get(f"/networks/{nid}/appliance/firewall/portForwardingRules", pages=False, quiet=True) or {}).get("rules") or []):
            allowed = ",".join(r.get("allowedIps") or []) or "any"
            m("inbound_exposure", {**O, "network": net, "kind": "port forward", "name": r.get("name") or "", "public": f"{r.get('protocol', '')}/{r.get('publicPort', '')}",
                                   "lan": f"{r.get('lanIp', '')}:{r.get('localPort', '')}", "allowed": allowed}, 1 if "any" in allowed.lower() else 0.5)
        for r in ((get(f"/networks/{nid}/appliance/firewall/oneToOneNatRules", pages=False, quiet=True) or {}).get("rules") or []):
            for a in r.get("allowedInbound") or [{}]:
                allowed = ",".join(a.get("allowedIps") or []) or "any"
                m("inbound_exposure", {**O, "network": net, "kind": "1:1 NAT", "name": r.get("name") or "", "public": f"{r.get('publicIp', '')} {a.get('protocol', '')}/{','.join(a.get('destinationPorts') or [])}",
                                       "lan": r.get("lanIp") or "", "allowed": allowed}, 1 if "any" in allowed.lower() else 0.5)
        # firmware
        fw = ((get(f"/networks/{nid}/firmwareUpgrades", pages=False, quiet=True) or {}).get("products") or {}).get("appliance") or {}
        if fw:
            cur = fw.get("currentVersion") or {}; avail = [v for v in fw.get("availableVersions") or [] if (v.get("releaseType") or "") == "stable"]
            newer = [v for v in avail if (v.get("releaseDate") or "") > (cur.get("releaseDate") or "")]
            m("firmware_info", {**O, "network": net, "current": cur.get("shortName") or cur.get("firmware") or "", "release_type": cur.get("releaseType") or "",
                                "latest_stable": (newer[-1] if newer else cur).get("shortName") or ""}, 1)
            m("firmware_update_available", {**O, "network": net}, 1 if newer else 0)
            rd = iso(cur.get("releaseDate"))
            if rd: m("firmware_release_timestamp", {**O, "network": net}, int(rd))
            nx = fw.get("nextUpgrade") or {}
            if iso(nx.get("time")): m("firmware_next_upgrade_timestamp", {**O, "network": net, "to": (nx.get("toVersion") or {}).get("shortName") or ""}, int(iso(nx.get("time"))))
    for ts, L in sorted(latest, key=lambda x: -x[0])[:100]: m("security_event_timestamp", L, int(ts))

    # dashboard admins, 2FA, licence
    admins = get(f"/organizations/{oid}/admins", pages=False) or []
    m("admins", O, len(admins))
    m("admins_without_2fa", O, sum(1 for a in admins if not a.get("twoFactorAuthEnabled") and (a.get("accountStatus") or "ok") == "ok"))
    for a in admins:
        m("admin_last_active_timestamp", {**O, "name": a.get("name") or "", "email": a.get("email") or "", "access": a.get("orgAccess") or "",
                                          "twofa": "yes" if a.get("twoFactorAuthEnabled") else "NO", "status": a.get("accountStatus") or "",
                                          "api_key": "yes" if a.get("hasApiKey") else "no"}, int(iso(a.get("lastActive")) or 0))
    ls = get(f"/organizations/{oid}/loginSecurity", pages=False, quiet=True)
    if isinstance(ls, dict): m("login_enforce_2fa", O, 1 if ls.get("enforceTwoFactorAuth") else 0)
    lic = get(f"/organizations/{oid}/licenses/overview", pages=False, quiet=True)
    if isinstance(lic, dict) and lic.get("expirationDate"):
        try: exp = _dt.datetime.strptime(lic["expirationDate"].replace(" UTC", ""), "%b %d, %Y").replace(tzinfo=_dt.timezone.utc).timestamp()
        except ValueError: exp = iso(lic["expirationDate"])
        if exp: m("license_expiry_timestamp", {**O, "status": lic.get("status") or ""}, int(exp))

    # who changed what in the Meraki dashboard, last 24 hours
    for c in (get(f"/organizations/{oid}/configurationChanges", {"timespan": 86400, "perPage": 5000}, pages=False) or [])[:100]:
        m("config_change_timestamp", {**O, "admin": c.get("adminEmail") or c.get("adminName") or "", "network": c.get("networkName") or "(organisation)",
                                      "page": c.get("page") or "", "label": c.get("label") or "", "old": str(c.get("oldValue") or "")[:80],
                                      "new": str(c.get("newValue") or "")[:80]}, int(iso(c.get("ts")) or 0))

if ORGS: sys.exit(0)
m("up", {}, 1 if OUT else 0)
m("collector_errors", {}, len(ERR)); m("collector_duration_seconds", {}, round(time.time() - START, 1))
m("collector_last_run_timestamp", {}, int(time.time()))
body = "\n".join(OUT) + "\n"
if DEBUG or PG == "none":
    print(body); log(f"{len(OUT)} metrics, {len(ERR)} errors" + (": " + "; ".join(ERR[:5]) if ERR else "")); sys.exit(0)
req = urllib.request.Request(f"{PG}/metrics/job/meraki", data=body.encode(), method="PUT", headers={"Content-Type": "text/plain"})
try:
    urllib.request.urlopen(req, timeout=30).read()
    log(f"pushed {len(OUT)} Meraki metrics ({sum(l.startswith('meraki_vpn_peer_reachable') for l in OUT)} VPN peers, "
        f"{sum(l.startswith('meraki_uplink_up') for l in OUT)} uplinks), {len(ERR)} errors")
except Exception as e: log("WARNING: push failed:", e); sys.exit(1)

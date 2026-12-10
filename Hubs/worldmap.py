#!/usr/bin/env python3
"""CABI world map: turns sites.yaml into Prometheus recording rules (and a ping probe) for the Service Health hub's "World map" tab.
  python3 worldmap.py            dry run: shows each site and its checks, writes worldmap-rules.yaml (+ site-ping-probe.yaml)
  python3 worldmap.py --check    asks Prometheus now: each check's result, every site-to-site tunnel and which site it belongs to,
                                 and ping times. Needs GRAFANA_TOKEN (set -a; source ~/.config/cabi/grafana.env; set +a). Read-only.
  python3 worldmap.py --apply    kubectl apply the rules and the probe, then:  python3 publish_hubs.py health --apply
Status per site: 1 all checks OK (green), 0.5 some failing (amber), 0 all failing (red), -1 no check has data yet (grey).
A check with no data (-1) is ignored when working out the colour - it means "not monitored", not "down".
Ping (blackbox ICMP of the site's public IP, job="site-ping") is shown as latency only - many FortiGates don't answer ping on WAN,
so it never turns a site red. The probe copies the prober/module/labels of the existing circuit-ping Probe."""
import json, os, re, ssl, subprocess, sys, urllib.parse, urllib.request, urllib.error, yaml
HERE = os.path.dirname(os.path.abspath(__file__)); F = os.path.join(HERE, "sites.yaml")
if not os.path.exists(F): sys.exit("No sites.yaml - copy sites.yaml.example to sites.yaml and fill in the checks")
sites = yaml.safe_load(open(F)).get("sites", [])
J = 'job="fortigate"'

def check_expr(s, c):
    if "vpn" in c:
        v = str(c["vpn"])
        if v == "auto":
            if not s.get("ip"): sys.exit(f"  {s['name']} / {c['name']}: 'vpn: auto' needs the site's ip")
            return f'max(fortigate_ipsec_tunnel_up{{{J},remote="{s["ip"]}"}})'
        return f'max(fortigate_ipsec_tunnel_up{{{J},tunnel=~"{v}"}})'
    if "uptimerobot" in c: return f'min(uptimerobot_monitor_up{{name=~"{c["uptimerobot"]}"}})'
    if "promql" in c: return f'max({c["promql"]})'
    sys.exit(f"  {s['name']} / {c['name']}: a check needs vpn:, uptimerobot: or promql:")

def meraki_dev(s):
    """The site's Meraki MX: matched by public IP (meraki: auto) or by Meraki network name (meraki: <regex>)."""
    v = str(s["meraki"])
    if v == "auto":
        if not s.get("ip"): sys.exit(f"  {s['name']}: 'meraki: auto' needs the site's ip")
        return f'meraki_device_up{{product="appliance",public_ip="{s["ip"]}"}}'
    return f'meraki_device_up{{product="appliance",network=~"{v}"}}'
def meraki_peer(s, metric):
    """metric as seen by the other end (the HQ hub) for this site's Meraki network."""
    return (f'max by (peer_network) ({metric}) and on (peer_network) '
            f'label_replace({meraki_dev(s)}, "peer_network", "$1", "network", "(.*)")')
def all_checks(s):
    cs = list(s.get("checks") or [])
    if s.get("meraki"):
        cs.append({"name": "Meraki MX online", "promql": meraki_dev(s)})
        if s.get("meraki_role") != "hub":
            cs.append({"name": "VPN to HQ (Meraki)", "promql": meraki_peer(s, 'meraki_vpn_peer_reachable{type="meraki"}')})
    return cs

def labels(s, **extra):
    return {"site": s["name"], "lat": str(s["lat"]), "lon": str(s["lon"]), "region": s.get("region", ""),
            "link": str(s.get("link") or "-"), "ip": str(s.get("ip") or "-"), **extra}
BY = "site, lat, lon, region, link, ip"

rules, used, ips = [], 0, []
for s in sites:
    checks = all_checks(s)
    if not checks: print(f"  {s['name']}: no checks yet - left off the map"); continue
    used += 1; print(f"  {s['name']:16} {s.get('link') or '':22} " + ", ".join(c["name"] for c in checks))
    for c in checks:
        rules.append({"record": "cabi:site_check", "expr": f"clamp_max({check_expr(s, c)}, 1) or vector(-1)", "labels": labels(s, check=c["name"])})
    if s.get("meraki") and s.get("meraki_role") != "hub":      # Meraki VPN latency / loss between this site and the hub
        rules.append({"record": "cabi:site_rtt_ms", "expr": f"avg({meraki_peer(s, 'meraki_vpn_peer_latency_ms')})", "labels": labels(s)})
        rules.append({"record": "cabi:site_loss_pct", "expr": f"avg({meraki_peer(s, 'meraki_vpn_peer_loss_percent')})", "labels": labels(s)})
    elif s.get("ip"):
        ips.append(s["ip"])
        rules.append({"record": "cabi:site_rtt_ms", "expr": f'max(probe_duration_seconds{{job="site-ping",instance="{s["ip"]}"}}) * 1000', "labels": labels(s)})
rules.append({"record": "cabi:site_status",
              "expr": f"((min by ({BY}) (cabi:site_check >= 0) + max by ({BY}) (cabi:site_check >= 0)) / 2) or (max by ({BY}) (cabi:site_check) * 0 - 1)"})
rules.append({"record": "cabi:site_checks_failing", "expr": f"count by ({BY}) (cabi:site_check == 0) or (cabi:site_status * 0)"})
doc = {"apiVersion": "monitoring.coreos.com/v1", "kind": "PrometheusRule",
       "metadata": {"name": "cabi-worldmap", "namespace": "monitoring", "labels": {"release": "prom-stack"}},
       "spec": {"groups": [{"name": "cabi.worldmap", "interval": "1m", "rules": rules}]}}
out = os.path.join(HERE, "worldmap-rules.yaml"); yaml.safe_dump(doc, open(out, "w"), sort_keys=False, allow_unicode=True)
print(f"{used} sites on the map, {sum(r['record'] == 'cabi:site_check' for r in rules)} checks -> {out}")

# ---- ping probe: a copy of the circuit-ping Probe with the sites' public IPs
probe_out = os.path.join(HERE, "site-ping-probe.yaml")
def kubectl(*a):
    try: return subprocess.run(["kubectl", *a], capture_output=True, text=True)
    except FileNotFoundError: return subprocess.CompletedProcess(a, 1, "", "kubectl not found")
r = kubectl("-n", "monitoring", "get", "probe", "-o", "json")
tmpl = None
if r.returncode == 0:
    for p in json.loads(r.stdout).get("items", []):
        if p["metadata"]["name"] == "circuit-ping" or p["spec"].get("jobName") == "circuit-ping": tmpl = p; break
if tmpl and ips:
    spec = {k: v for k, v in tmpl["spec"].items() if k not in ("targets", "jobName")}
    probe = {"apiVersion": "monitoring.coreos.com/v1", "kind": "Probe",
             "metadata": {"name": "site-ping", "namespace": "monitoring", "labels": tmpl["metadata"].get("labels", {})},
             "spec": {**spec, "jobName": "site-ping", "targets": {"staticConfig": {"static": ips}}}}
    yaml.safe_dump(probe, open(probe_out, "w"), sort_keys=False); print(f"Ping probe for {len(ips)} site IPs -> {probe_out}")
else:
    probe_out = None
    print("No circuit-ping Probe found to copy (kubectl get probe -n monitoring) - ping times will show '-'; the map still works.")

# ---- --check: what Prometheus says right now
if "--check" in sys.argv:
    sys.path.insert(0, HERE); import cabi_dash as K
    G = os.environ.get("GRAFANA_URL", "https://internal-grafana.cabi.org").rstrip("/"); TOK = os.environ.get("GRAFANA_TOKEN") or sys.exit("GRAFANA_TOKEN not set")
    def prom(q):
        url = f"{G}/api/datasources/proxy/uid/{K.PROM['uid']}/api/v1/query?" + urllib.parse.urlencode({"query": q})
        try: return json.load(urllib.request.urlopen(urllib.request.Request(url, headers={"Authorization": f"Bearer {TOK}"}),
                                                     context=ssl.create_default_context(), timeout=60))["data"]["result"]
        except urllib.error.HTTPError as e: return "ERROR " + e.read().decode()[:150]
    print("\n== Checks now   (OK = 1, FAIL = 0, NO DATA = the query matches nothing -> fix the check)")
    bad = 0
    for s in sites:
        for c in all_checks(s):
            res = prom(check_expr(s, c))
            st = res if isinstance(res, str) else ("NO DATA" if not res else ("OK" if float(res[0]["value"][1]) >= 1 else "FAIL"))
            bad += st != "OK"; print(f"  {st:8} {s['name']:16} {c['name']}")
    print("\n== Site-to-site tunnels on the FortiGates   (remote = the other end's public IP)")
    owner = {s["ip"]: s["name"] for s in sites if s.get("ip")}
    for t in sorted(prom(f"fortigate_ipsec_tunnel_up{{{J}}}") or [], key=lambda t: (t["metric"].get("site", ""), t["metric"].get("tunnel", ""))):
        m = t["metric"]; who = owner.get(m.get("remote", ""), "-- not in sites.yaml")
        print(f"  {'up  ' if t['value'][1] == '1' else 'DOWN'} {m.get('site', ''):8} {m.get('tunnel', ''):28} {m.get('remote', ''):16} {who}")
    print("\n== Meraki appliances (MX)   (public IP is what 'meraki: auto' matches on)")
    mx = prom('meraki_device_up{product="appliance"}')
    if not mx: print("  no Meraki data - is the meraki collector installed? (meraki/install-meraki-collector.sh)")
    for d in sorted(mx or [], key=lambda d: d["metric"].get("network", "")):
        dm = d["metric"]; ip = dm.get("public_ip", "")
        who = owner.get(ip) or next((x["name"] for x in sites if x.get("meraki") not in (None, "auto") and re.fullmatch(str(x["meraki"]), dm.get("network", ""))), "-- not in sites.yaml")
        print(f"  {dm.get('status', ''):9} {dm.get('network', ''):34} {dm.get('model', ''):8} {ip:16} {who}")
    print("\n== Dial-up IPsec groups on the FortiGates (offices may connect this way)")
    for t in prom("fortigate_ipsec_dialup_connected{%s}" % J) or []:
        print(f"  {t['metric'].get('site', ''):8} {t['metric'].get('tunnel', ''):28} {t['value'][1]} connected")
    print("\n== Ping from the cluster (site-ping probe)")
    pr = prom('probe_success{job="site-ping"}')
    if not pr: print("  no site-ping data yet (applied in the last minute, or no probe)")
    for p in pr or []:
        ip = p["metric"]["instance"]; d = prom(f'probe_duration_seconds{{job="site-ping",instance="{ip}"}}')
        ms = f"{float(d[0]['value'][1]) * 1000:.0f} ms" if d and not isinstance(d, str) else "-"
        print(f"  {'reply   ' if p['value'][1] == '1' else 'no reply'} {owner.get(ip, ip):16} {ip:16} {ms}")
    print(f"\n{bad} check(s) not OK. NO DATA on a vpn check: put the tunnel name from the list above in sites.yaml (vpn: <name>).\n"
          f"NO DATA on a Meraki check: the MX's public IP differs from the site's ip - set  meraki: <network name>  from the Meraki list.")

if "--apply" in sys.argv:
    for f in [out, probe_out]:
        if f: r = kubectl("apply", "-f", f); print((r.stdout or r.stderr).strip())
    print("Now: python3 publish_hubs.py health --apply")
elif "--check" not in sys.argv: print("Dry run - add --check to test against Prometheus, --apply to load the rules.")

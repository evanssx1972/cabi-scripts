#!/usr/bin/env python3
"""Infrastructure monitoring (replaces WhatsUp Gold) - turns infra-devices.csv into what Prometheus needs.
   python3 build_infra_targets.py [infra-devices.csv]
Writes (same folder):
   infra-targets.yaml      ScrapeConfigs infra-icmp / infra-http / infra-https / infra-dns / infra-tcp -> the infra-blackbox exporter
   infra-rules.yaml        PrometheusRule cabi-infra-rules: device list (infra:device_info), Meraki-only checks, and the
                           recording rules infra:check_up / infra:device_up / infra:device_state / infra:site_up ...
   agents-windows.txt      servers that should run windows_exporter (one AD name per line) - for Deploy-WindowsExporter.ps1 / PDQ
   infra-linux-targets.yaml  ScrapeConfig for node_exporter on the agent=linux servers (job="linux")
Every probe carries: device, site, type, criticality, gateway, parent, alerts, check. Nothing here needs PyYAML (YAML is written by hand).
Then on kubernetes-master-01:  ./install-infra.sh --targets"""
import csv, json, os, re, sys
from collections import OrderedDict

SRC = sys.argv[1] if len(sys.argv) > 1 else "infra-devices.csv"
HERE = os.path.dirname(os.path.abspath(SRC))
BLACKBOX = "infra-blackbox.monitoring.svc:9115"
LABELS = ("device", "site", "type", "criticality", "gateway", "parent", "alerts")
STATUS = ("meraki", "fortiap")          # status from another collector - no address needed
MODULE = {"icmp": "icmp", "http": "http_any", "https": "http_any", "dns": "dns_cabi", "tcp": "tcp_connect"}


def q(v):            # YAML-safe double-quoted string
    return json.dumps(str(v), ensure_ascii=False)


def rx(v):           # regex-escape for Prometheus (Go RE2): metacharacters only - Python's re.escape writes "\ " for a space, which RE2 rejects
    return re.sub(r"([\\.+*?()|\[\]{}^$])", r"\\\1", str(v))


def plabel(v):       # PromQL label value
    return str(v).replace("\\", "\\\\").replace('"', '\\"')


rows, errors, seen = [], [], set()
with open(SRC, encoding="utf-8-sig") as f:
    lines = [l for l in f if l.strip() and not l.lstrip().startswith("#")]
for n, r in enumerate(csv.DictReader(lines), start=2):
    r = {k.strip(): (v or "").strip() for k, v in r.items() if k}
    if not r.get("name"): continue
    if r["name"] in seen: errors.append(f"line {n}: device name '{r['name']}' is used twice - names must be unique"); continue
    seen.add(r["name"])
    if r.get("criticality", "standard") not in ("critical", "standard", "info"):
        errors.append(f"line {n}: {r['name']}: criticality must be critical, standard or info"); continue
    r["checks"] = [c.strip() for c in r.get("checks", "").replace(",", ";").split(";") if c.strip()]
    if r.get("address") and "icmp" not in r["checks"]: r["checks"].insert(0, "icmp")
    if not r.get("address") and [c for c in r["checks"] if c not in STATUS]:
        errors.append(f"line {n}: {r['name']}: checks {r['checks']} need an address"); continue
    for c in r["checks"]:
        if c.split(":")[0] not in ("icmp", "http", "https", "dns", "tcp") + STATUS:
            errors.append(f"line {n}: {r['name']}: unknown check '{c}'")
        if c.startswith("tcp") and not re.fullmatch(r"tcp:\d+", c):
            errors.append(f"line {n}: {r['name']}: write TCP checks as tcp:<port>, e.g. tcp:25")
    r["agent"] = (r.get("agent") or "none").lower()
    if r["agent"] not in ("windows", "linux", "marklogic", "k8s", "none"):
        errors.append(f"line {n}: {r['name']}: agent must be windows, linux, marklogic, k8s or none")
    r["services"] = [x.strip() for x in (r.get("services") or "").replace(",", ";").split(";") if x.strip()]
    if r["services"] and r["agent"] != "windows":
        errors.append(f"line {n}: {r['name']}: services need agent=windows (they are read from windows_exporter)")
    r["alerts"] = "no" if r.get("alerts", "yes").lower() in ("no", "n", "false", "0") else "yes"
    r["gateway"] = "yes" if r.get("gateway", "").lower() in ("yes", "y", "true", "1") else "no"
    rows.append(r)
gw_names = {r["name"] for r in rows if r["gateway"] == "yes"}
for r in rows:
    if r.get("parent") and r["parent"] not in gw_names:
        errors.append(f"{r['name']}: parent '{r['parent']}' is not a device with gateway=yes")
if errors:
    print("Fix these in", SRC, "first:\n  " + "\n  ".join(errors)); sys.exit(1)


def short(r):        # the name windows_exporter / node_exporter report as instance: lower-case host, no domain, no "(iOmart)" / " - Prophix"
    n = r.get("host") if "." in (r.get("host") or "") and " " not in r["host"] else r["name"]
    n = re.split(r"\s+[-(]", n)[0]
    return n.split(".")[0].strip().lower()


def shorts(r):       # every name the agent might report for this machine: WUG name, WUG host name, address (WUG data is not always consistent)
    out = []
    for n in (r["name"], r.get("host") or ""):
        n = re.split(r"\s+[-(]", n)[0].split(".")[0].strip().lower()
        if n and not n.isdigit() and n not in out: out.append(n)
    if r.get("address"): out.append(r["address"])
    return out


def labels(r, check):
    L = OrderedDict((k, r.get("name") if k == "device" else r.get(k, "")) for k in LABELS)
    L["check"] = check
    if not L["parent"]: L["parent"] = "none"
    return L


def target(r, check):
    kind, _, arg = check.partition(":")
    host = r["host"] if "." in r.get("host", "") and " " not in r["host"] else r["address"]
    if kind == "icmp": return r["address"]
    if kind == "dns": return r["address"]
    if kind == "tcp": return f"{r['address']}:{arg}"
    path = arg if arg.startswith("/") else "/"
    return f"{kind}://{host}{path}"


# ------------------------------------------------------------------ ScrapeConfigs
groups = OrderedDict((k, []) for k in ("icmp", "http", "https", "dns", "tcp"))
for r in rows:
    for c in r["checks"]:
        kind = c.split(":")[0]
        if kind in groups: groups[kind].append((target(r, c), labels(r, kind if kind != "tcp" else c)))
out = ["# Generated by build_infra_targets.py from infra-devices.csv - do not edit, edit the CSV and re-run.",
       "# kubectl apply -f infra-targets.yaml   (install-infra.sh does this)"]
for kind, items in groups.items():
    if not items: continue
    out += ["---", "apiVersion: monitoring.coreos.com/v1alpha1", "kind: ScrapeConfig", "metadata:",
            f"  name: infra-{kind}", "  namespace: monitoring", "  labels:", "    release: prom-stack", "spec:",
            "  # no scrapeInterval/scrapeTimeout: the ScrapeConfig CRD on this cluster is older - Prometheus' global 30s is used",
            "  metricsPath: /probe", "  relabelings:",
            "    - sourceLabels: [__address__]", "      targetLabel: __param_target",
            "    - sourceLabels: [__address__]", "      targetLabel: instance",
            "    - targetLabel: __param_module", f"      replacement: {MODULE[kind]}",
            "    - targetLabel: __address__", f"      replacement: {BLACKBOX}",
            "    - targetLabel: job", f"      replacement: infra-{kind}",
            "  staticConfigs:"]
    for t, L in items:
        out.append("    - labels: {" + ", ".join(f"{k}: {q(v)}" for k, v in L.items()) + "}")
        out.append(f"      targets: [{q(t)}]")
open(os.path.join(HERE, "infra-targets.yaml"), "w", encoding="utf-8").write("\n".join(out) + "\n")

# ------------------------------------------------------------------ rules
DEV = "device, site, type, criticality, gateway, parent, alerts"
R = ["# Generated by build_infra_targets.py from infra-devices.csv - do not edit, edit the CSV and re-run.",
     "# kubectl apply -f infra-rules.yaml   (install-infra.sh does this). Alerts are separate: infra-alerts.yaml.",
     "apiVersion: monitoring.coreos.com/v1", "kind: PrometheusRule", "metadata:", "  name: cabi-infra-rules", "  namespace: monitoring",
     "  labels:", "    release: prom-stack", "spec:", "  groups:",
     "    - name: cabi.infra.inventory", "      rules:"]


def rec(name, expr, L=None, indent="        "):
    R.append(f"{indent}- record: {name}")
    R.append(f"{indent}  expr: {q(expr)}")
    if L: R.append(f"{indent}  labels: {{" + ", ".join(f"{k}: {q(v)}" for k, v in L.items()) + "}")


for r in rows:   # the device list itself, so the dashboard can show devices with no data at all
    L = labels(r, "")
    del L["check"]
    L.update(address=r.get("address") or "-", checks=";".join(r["checks"] + [f"service:{x}" for x in r["services"]]), agent=r["agent"],
             snmp=r.get("snmp") or "no", notes=(r.get("notes") or "")[:200])
    rec("infra:device_info", "vector(1)", L)
for r in rows:   # Meraki cloud status for devices WhatsUp Gold watched that way
    if "meraki" in r["checks"]:
        L = labels(r, "meraki"); L["instance"] = "Meraki cloud"
        rec("infra:extra_check", f'max(meraki_device_up{{name="{plabel(r["name"])}"}})', L)
for r in rows:   # FortiAP status from the FortiGate collector (the AP's name label may be "name" or "ap")
    if "fortiap" in r["checks"]:
        L = labels(r, "fortiap"); L["instance"] = "FortiGate"
        n_ = plabel(r["name"])
        rec("infra:extra_check", f'max(fortigate_ap_up{{name="{n_}"}} or fortigate_ap_up{{ap="{n_}"}})', L)
for r in rows:   # Windows services WhatsUp Gold watched, read from windows_exporter (1 = running)
    for svc in r["services"]:
        L = labels(r, "service"); L["instance"] = svc
        inst = "|".join(rx(x) for x in shorts(r)); sv = rx(svc)
        # windows_exporter 0.32+ labels the service "service", older versions "name" - accept either
        rec("infra:extra_check", f'max(windows_service_state{{job="windows", instance=~`(?i)({inst})`, service=~`(?i){sv}`, state="running"}} '
                                  f'or windows_service_state{{job="windows", instance=~`(?i)({inst})`, name=~`(?i){sv}`, state="running"}})', L)
for r in rows:   # is the monitoring agent (disk / CPU / memory) reporting? 1 = yes, 0 = installed but not answering, missing = not installed
    if r["agent"] == "none": continue
    L = labels(r, ""); del L["check"]; L["agent"] = r["agent"]
    names = "|".join(rx(x) for x in shorts(r))
    rec("infra:agent_up", f'max(up{{job=~"windows|linux|node-exporter", instance=~`(?i)({names})(:[0-9]+)?`}})', L)
R += ["    - name: cabi.infra", "      rules:"]
# a probe counts as up if any attempt in the last 2 minutes worked (4 tries): one lost ping over a long VPN is not an outage.
# 'and on (device) infra:device_info' drops devices just removed from the CSV straight away (their last results linger 2 min)
rec("infra:check_up", f'max by ({DEV}, check, instance) (max_over_time(probe_success{{job=~"infra-.*"}}[2m])) and on (device) infra:device_info or infra:extra_check')
rec("infra:device_up", f'max by ({DEV}) (infra:check_up{{check=~"icmp|meraki|fortiap"}})')
rec("infra:device_checks_failing", f'count by ({DEV}) (infra:check_up{{check!~"icmp|meraki|fortiap"}} == 0) or (infra:device_up * 0)')
rec("infra:device_state", "(1 - infra:device_up) * 2 + infra:device_up * clamp_max(infra:device_checks_failing, 1)")
rec("infra:device_rtt_seconds", f'max by ({DEV}) (probe_duration_seconds{{job="infra-icmp"}}) and on (device) (infra:device_up == 1)')
rec("infra:site_up", 'max by (site) (infra:device_up{gateway="yes"})')
rec("infra:site_devices", "count by (site) (infra:device_info)")
rec("infra:site_devices_down", 'sum by (site) (1 - infra:device_up{alerts="yes"})')
rec("infra:no_data", f'max by ({DEV}) (infra:device_info) unless on (device) infra:device_up')
rec("infra:agent_missing", f'max by ({DEV}, agent) (infra:device_info{{agent!="none"}}) unless on (device) (infra:agent_up == 1)')
open(os.path.join(HERE, "infra-rules.yaml"), "w", encoding="utf-8").write("\n".join(R) + "\n")

# ------------------------------------------------------------------ agents
with open(os.path.join(HERE, "agents-windows.txt"), "w", encoding="utf-8") as f:
    f.write("\n".join(sorted({short(r).upper() for r in rows if r["agent"] == "windows"})) + "\n")
lin = [r for r in rows if r["agent"] == "linux"]
L = ["# Generated by build_infra_targets.py - servers with agent=linux in infra-devices.csv (node_exporter on TCP 9100, job=\"linux\").",
     "# Install the agent on each first: sudo bash install-node-exporter.sh   (RHEL; see the note in it for Ubuntu/Debian)",
     "apiVersion: monitoring.coreos.com/v1alpha1", "kind: ScrapeConfig", "metadata:", "  name: infra-linux-servers", "  namespace: monitoring",
     "  labels:", "    release: prom-stack", "spec:", "  metricsPath: /metrics", "  relabelings:",
     "    - targetLabel: job", "      replacement: linux",
     # instance = short host name (ckan-dev.cabi.org:9100 -> ckan-dev); an IP address is kept whole (172.20.0.23:9100 -> 172.20.0.23)
     "    - sourceLabels: [__address__]", "      regex: '([^:]+)(:[0-9]+)?'", "      targetLabel: instance", "      replacement: '${1}'",
     "    - sourceLabels: [instance]", "      regex: '([A-Za-z][^.]*)[.].*'", "      targetLabel: instance", "      replacement: '${1}'",
     "  staticConfigs:"]
if lin:
    L += ["    - labels: {app: \"infra\"}", "      targets:"] + [f"        - {q((r['host'] if '.' in r.get('host', '') else r['address']) + ':9100')}" for r in lin]
else:
    L += ["    []"]
open(os.path.join(HERE, "infra-linux-targets.yaml"), "w", encoding="utf-8").write("\n".join(L) + "\n")

n = {k: len(v) for k, v in groups.items()}
print(f"{len(rows)} devices, {len(gw_names)} site gateways -> probes: " + ", ".join(f"{k} {v}" for k, v in n.items()) +
      f", meraki {sum('meraki' in r['checks'] for r in rows)}, fortiap {sum('fortiap' in r['checks'] for r in rows)}")
print(f"agents: windows {sum(r['agent'] == 'windows' for r in rows)}, linux {len(lin)}, marklogic {sum(r['agent'] == 'marklogic' for r in rows)}, "
      f"k8s {sum(r['agent'] == 'k8s' for r in rows)}; service monitors {sum(len(r['services']) for r in rows)}")
print("Wrote infra-targets.yaml, infra-rules.yaml, infra-linux-targets.yaml, agents-windows.txt. Next: ./install-infra.sh --targets")

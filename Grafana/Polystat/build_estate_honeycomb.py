#!/usr/bin/env python3
"""Builds estate-honeycomb-dashboard.json: one Polystat honeycomb per area, one hexagon per server/node/site/device.
   python3 build_estate_honeycomb.py      -> writes estate-honeycomb-dashboard.json next to this script
Each hexagon's value is a score: 0 = OK (green), 1 = warning (amber), 2 = problem (red).
Needs the Polystat plugin (grafana-polystat-panel) - see install-polystat.sh."""
import json, os

DS = {"type": "prometheus", "uid": "PBFA97CFB590B2093"}
GREEN, AMBER, RED = "#2f6b3a", "#8a6d1a", "#8e2b2b"


def tag(expr, check):
    """Give each check its own 'check' label so 'or' keeps them all; the outer max picks the worst."""
    return f'label_replace({expr}, "check", "{check}", "", "")'


def worst(by, checks, name_from=None):
    inner = "\n  or ".join(tag(e, c) for c, e in checks)
    q = f"max by ({by}) (\n    {inner}\n)"
    if name_from:  # short host name from "host.cabi.org:9182"; IP addresses kept whole
        q = f'label_replace({q}, "name", "$1", "{name_from}", "(\\\\d+\\\\.\\\\d+\\\\.\\\\d+\\\\.\\\\d+|[^.:]+).*")'
    return q


WINDOWS = worst("instance", [
    ("down",      '2 * (max by (instance) (up{job="windows"}) == bool 0)'),
    ("disk_crit", '2 * (min by (instance) (cabi:windows_disk_free:percent) < bool 5)'),
    ("disk_low",  'min by (instance) (cabi:windows_disk_free:percent) < bool 15'),
    ("cpu",       'max by (instance) (avg_over_time(cabi:windows_cpu_used:percent[30m])) > bool 90'),
    ("memory",    'max by (instance) (avg_over_time(cabi:windows_memory_used:percent[30m])) > bool 95'),
], name_from="instance")

LINUX = worst("instance", [
    ("down",      '2 * (max by (instance) (up{job="linux"}) == bool 0)'),
    ("disk_crit", '2 * (min by (instance) (cabi:linux_disk_free:percent) < bool 5)'),
    ("read_only", '2 * (max by (instance) (node_filesystem_readonly{job="linux",fstype=~"xfs|ext4|ext3|btrfs"}) == bool 1)'),
    ("marklogic", '2 * (max by (instance) (node_systemd_unit_state{job="linux",name="MarkLogic.service",state="active"}) == bool 0)'),
    ("disk_low",  'min by (instance) (cabi:linux_disk_free:percent) < bool 15'),
    ("cpu",       'max by (instance) (avg_over_time(cabi:linux_cpu_used:percent[30m])) > bool 90'),
    ("memory",    'max by (instance) (avg_over_time(cabi:linux_memory_used:percent[30m])) > bool 95'),
], name_from="instance")

K8S = worst("node", [
    ("not_ready", '2 * (max by (node) (cabi:k8s_node_ready) == bool 0)'),
    ("pressure",  'max by (node) (cabi:k8s_node_pressure:count) > bool 0'),
])

SITES = worst("instance", [
    ("down",      '2 * (max by (instance) (probe_success{job=~".*blackbox.*"}) == bool 0)'),
    ("cert_3d",   '2 * (min by (instance) ((probe_ssl_earliest_cert_expiry{job=~".*blackbox.*"} - time()) / 86400) < bool 3)'),
    ("cert_14d",  'min by (instance) ((probe_ssl_earliest_cert_expiry{job=~".*blackbox.*"} - time()) / 86400) < bool 14'),
])

# wug_device_status: 0 up, 1 some monitors down, 2 down, 3 maintenance, 4 unknown -> score 0/1/2/0/1
WUG = worst("name", [
    ("down",    '2 * (max by (name) (wug_device_status) == bool 2)'),
    ("partial", 'max by (name) (wug_device_status) == bool 1'),
    ("unknown", 'max by (name) (wug_device_status) == bool 4'),
])

SCORE_HELP = ("**Green** = OK · **amber** = warning · **red** = problem. Hover a hexagon for its name and score; "
              "click to open the detail dashboard. Problems are sorted first.")


def polystat(pid, title, desc, expr, legend, link, x, y, w, h, size=34):
    return {
        "id": pid, "type": "grafana-polystat-panel", "title": title,
        "description": desc + "\n\n" + SCORE_HELP,
        "datasource": DS, "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "targets": [{"datasource": DS, "refId": "A", "expr": expr, "legendFormat": legend,
                     "range": True, "instant": False}],
        "links": [{"title": "Open the detail dashboard", "url": link + "?${__url_time_range}"}],
        "fieldConfig": {"defaults": {"unit": "none", "decimals": 0}, "overrides": []},
        "options": {
            "autoSizeColumns": True, "autoSizeRows": True, "autoSizePolygons": False,
            "globalPolygonSize": size, "layoutDisplayLimit": 300, "layoutNumColumns": 12, "layoutNumRows": 12,
            "globalShape": "hexagon_pointed_top", "globalPolygonBorderSize": 2,
            "globalPolygonBorderColor": "rgba(0, 0, 0, 0)", "globalGradientsEnabled": False,
            "globalFillColor": GREEN,
            "globalOperator": "current", "globalDecimals": 0, "globalUnitFormat": "none",
            "globalDisplayMode": "all", "globalShowValueEnabled": False,
            "globalAutoScaleFonts": True, "globalFontSize": 12,
            "globalTextFontFamily": "Roboto", "globalTextFontAutoColorEnabled": True, "globalTextFontColor": "#ffffff",
            "ellipseEnabled": True, "ellipseCharacters": 14,
            "globalThresholdsConfig": [
                {"color": GREEN, "state": 0, "value": 0},
                {"color": AMBER, "state": 1, "value": 1},
                {"color": RED,   "state": 2, "value": 2},
            ],
            "globalClickthrough": link, "globalClickthroughNewTabEnabled": False,
            "globalClickthroughSanitizedEnabled": True,
            "globalTooltipsEnabled": True, "globalTooltipsShowTimestampEnabled": True,
            "globalTooltipsFontFamily": "Roboto", "globalShowTooltipColumnHeadersEnabled": True,
            "tooltipDisplayMode": "all", "tooltipDisplayTextTriggeredEmpty": "OK",
            "tooltipPrimarySortByField": "thresholdLevel", "tooltipPrimarySortDirection": 2,
            "tooltipSecondarySortByField": "name", "tooltipSecondarySortDirection": 1,
            "sortByField": "thresholdLevel", "sortByDirection": 2,
            "compositeConfig": {"enabled": False, "composites": [], "animationSpeed": "2500"},
            "overrideConfig": {"overrides": []},
        },
    }


INTRO = (
    "**What it's for:** the whole estate at a glance. Each hexagon is one server, Kubernetes node, website or "
    "network device. Look for amber or red, then click it to open the detail dashboard.\n\n"
    "| Area | Red (problem) | Amber (warning) | Data |\n|---|---|---|---|\n"
    "| Windows servers | not reporting, a disk under 5% free | a disk under 15%, CPU over 90% or memory over 95% for 30 min | windows_exporter |\n"
    "| Linux servers | not reporting, a disk under 5%, a read-only filesystem, MarkLogic stopped | a disk under 15%, CPU over 90% or memory over 95% for 30 min | node_exporter |\n"
    "| Kubernetes nodes | node not Ready | memory, disk or PID pressure | kube-state-metrics |\n"
    "| Websites | check failing, certificate expires within 3 days | certificate expires within 14 days | blackbox |\n"
    "| Network devices | down in WhatsUp Gold | some monitors down, or state unknown (maintenance shows green) | WhatsUp Gold, every 2 min |\n\n"
    "Same limits as the email alerts, but shown straight away (alerts wait 10-30 minutes). Built with the Polystat plugin."
)

panels = [
    {"id": 1, "type": "text", "title": "", "gridPos": {"x": 0, "y": 0, "w": 24, "h": 8},
     "description": "How to read this dashboard.", "options": {"mode": "markdown", "content": INTRO}},
    polystat(2, "Windows servers", "One hexagon per Windows server reporting to Prometheus (job=\"windows\").",
             WINDOWS, "{{name}}", "/d/cabi-windows", 0, 8, 12, 11),
    polystat(3, "Linux servers", "One hexagon per Linux server with node_exporter (job=\"linux\"), including the MarkLogic hosts.",
             LINUX, "{{name}}", "/d/cabi-linux", 12, 8, 12, 11),
    polystat(4, "Kubernetes nodes (on-prem)", "One hexagon per node in the on-prem cluster.",
             K8S, "{{node}}", "/d/cabi-k8s-health", 0, 19, 12, 9),
    polystat(5, "Websites and internal sites", "One hexagon per URL checked by the blackbox exporter.",
             SITES, "{{instance}}", "/d/cabi-overview", 12, 19, 12, 9, size=30),
    polystat(6, "Network and other devices (WhatsUp Gold)", "One hexagon per device in WhatsUp Gold.",
             WUG, "{{name}}", "/d/cabi-wug", 0, 28, 24, 14, size=28),
]

dash = {
    "uid": "cabi-estate-honeycomb", "title": "Estate Honeycomb",
    "description": "One hexagon per server, node, site and device - green, amber or red.",
    "tags": ["cabi", "estate", "overview"], "timezone": "browser", "editable": True,
    "refresh": "1m", "time": {"from": "now-1h", "to": "now"}, "schemaVersion": 39,
    "graphTooltip": 0, "annotations": {"list": []}, "templating": {"list": []},
    "links": [
        {"title": "Service Health Overview", "type": "link", "url": "/d/cabi-overview"},
        {"title": "Alerts", "type": "link", "url": "/d/cabi-alerts"},
    ],
    "panels": panels,
}

out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "estate-honeycomb-dashboard.json")
with open(out, "w") as f:
    json.dump(dash, f, indent=2)
print("wrote", out)

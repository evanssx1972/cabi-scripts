#!/usr/bin/env python3
"""Kubernetes Health dashboard (cabi-k8s-health): adds a "Node reboots and versions" section straight after the Summary section, to match the
health email - nodes needing a reboot, uptime, Ubuntu / kernel / containerd / kubelet per node, and the running version of each
platform component. All live from Prometheus (kube-state-metrics, node-exporter, node-reboot-check). Backs up first.
Safe to re-run (replaces its own panels, ids 1601-1630).
v3 (1 Dec 2026): uptime limited to Kubernetes nodes (kube_node_info), so other servers with node_exporter (MarkLogic) are left out.
   python3 patch-k8s-health-versions.py"""
import base64, json, os, subprocess, sys, time, urllib.request, urllib.error
UID = 'cabi-k8s-health'; LO, HI = 1601, 1630
G = os.environ.get('GRAFANA_URL', 'https://internal-grafana.cabi.org').rstrip('/')
pw = base64.b64decode(subprocess.check_output(['kubectl', '-n', 'monitoring', 'get', 'secret', 'grafana', '-o', 'jsonpath={.data.admin-password}'])).decode()
auth = 'Basic ' + base64.b64encode(f'admin:{pw}'.encode()).decode()
def api(path, body=None):
    req = urllib.request.Request(G + path, data=json.dumps(body).encode() if body is not None else None, method='POST' if body is not None else 'GET',
                                 headers={'Authorization': auth, 'Content-Type': 'application/json'})
    try:
        with urllib.request.urlopen(req, timeout=60) as r: return r.status, json.load(r)
    except urllib.error.HTTPError as e: return e.code, json.loads(e.read() or b'{}')
DS = {'type': 'prometheus', 'uid': '${datasource}'}
n = [LO]
def nid(): n[0] += 1; return n[0] - 1
def T(expr, ref='A', table=False):
    t = {'refId': ref, 'datasource': DS, 'expr': expr, 'instant': True}
    if table: t['format'] = 'table'
    return t
def stat(title, expr, x, y, desc, steps, unit='none', nov='0'):
    return {'id': nid(), 'type': 'stat', 'title': title, 'description': desc, 'datasource': DS, 'gridPos': {'x': x, 'y': y, 'w': 4, 'h': 4},
            'targets': [T(expr)], 'fieldConfig': {'defaults': {'unit': unit, 'decimals': 0, 'noValue': nov, 'color': {'mode': 'thresholds'},
            'thresholds': {'mode': 'absolute', 'steps': steps}}, 'overrides': []},
            'options': {'colorMode': 'background', 'graphMode': 'none', 'textMode': 'value', 'justifyMode': 'center', 'reduceOptions': {'calcs': ['lastNotNull'], 'fields': '', 'values': False}}}
GOOD1 = [{'color': 'green', 'value': None}, {'color': 'orange', 'value': 2}]          # 1 = all nodes the same
ANY = [{'color': 'green', 'value': None}, {'color': 'orange', 'value': 1}]
def col(name, props): return {'matcher': {'id': 'byName', 'options': name}, 'properties': props}
CT = {'id': 'custom.cellOptions', 'value': {'type': 'color-text'}}
IMG = ('(?i).*(kube-apiserver|kube-controller-manager|kube-scheduler|/etcd|kube-proxy|coredns|calico/node|calico/kube-controllers|'
       'longhorn-manager|longhorn-instance-manager|longhorn-engine|metallb/controller|metallb/speaker|cert-manager-controller|'
       'ingress-nginx/controller|nginx-ingress|rabbitmq|prometheus/prometheus|grafana/grafana|datalust/seq).*')
y = 0
P = [{'id': nid(), 'type': 'row', 'title': 'Node reboots and versions', 'collapsed': False, 'gridPos': {'x': 0, 'y': y, 'w': 24, 'h': 1}, 'panels': []}]; y += 1
P += [stat('Nodes needing reboot', 'count(max by (node) (node_reboot_required) == 1) or vector(0)', 0, y,
           'Nodes where Ubuntu has installed updates (kernel or libraries) that only take effect after a reboot. From the node-reboot-check DaemonSet. Drain, reboot and uncordon one node at a time.', ANY),
      stat('Longest uptime', 'max(label_replace((time() - node_boot_time_seconds) * on(instance) group_left(nodename) node_uname_info, "node", "$1", "nodename", "(.*)") and on (node) kube_node_info) / 86400', 4, y,
           'Days since the longest-running node last rebooted. Long uptimes usually mean kernel updates are waiting.',
           [{'color': 'green', 'value': None}, {'color': 'orange', 'value': 60}, {'color': 'red', 'value': 120}], unit='d', nov='-'),
      stat('Kernel versions', 'count(count by (kernel_version) (kube_node_info))', 8, y,
           'How many different Linux kernels the nodes are running. 1 = all the same; more means some nodes have not been rebooted onto the latest kernel.', GOOD1, nov='-'),
      stat('Ubuntu versions', 'count(count by (os_image) (kube_node_info))', 12, y, 'How many different Ubuntu releases the nodes run. 1 = all the same.', GOOD1, nov='-'),
      stat('containerd versions', 'count(count by (container_runtime_version) (kube_node_info))', 16, y, 'How many different container runtime versions. 1 = all the same.', GOOD1, nov='-'),
      stat('Kubelet versions', 'count(count by (kubelet_version) (kube_node_info))', 20, y, 'How many different kubelet versions. 1 = all the same (more is normal only during an upgrade).', GOOD1, nov='-')]
y += 4
P.append({'id': nid(), 'type': 'table', 'title': 'Node versions, reboots and uptime', 'datasource': DS, 'gridPos': {'x': 0, 'y': y, 'w': 14, 'h': 12},
  'description': 'Per node: Ubuntu, kernel, container runtime and kubelet (kube-state-metrics), whether a reboot is waiting and since when (node-reboot-check), and uptime (node-exporter). Same as the Node Versions table in the health email.',
  'targets': [T('kube_node_info', 'A', True), T('max by (node) (node_reboot_required)', 'B', True),
              T('max by (node) (label_replace((time() - node_boot_time_seconds) * on(instance) group_left(nodename) node_uname_info, "node", "$1", "nodename", "(.*)") and on (node) kube_node_info)', 'C', True),
              T('max by (node) (node_reboot_required_since_seconds > 0) * 1000', 'D', True)],
  'transformations': [{'id': 'merge', 'options': {}},
                      {'id': 'filterFieldsByName', 'options': {'include': {'names': ['node', 'os_image', 'kernel_version', 'container_runtime_version', 'kubelet_version', 'Value #B', 'Value #D', 'Value #C']}}},
                      {'id': 'organize', 'options': {'indexByName': {'node': 0, 'Value #B': 1, 'Value #D': 2, 'Value #C': 3, 'os_image': 4, 'kernel_version': 5, 'container_runtime_version': 6, 'kubelet_version': 7},
                        'renameByName': {'node': 'Node', 'Value #B': 'Reboot needed', 'Value #D': 'Waiting since', 'Value #C': 'Uptime', 'os_image': 'Ubuntu',
                                         'kernel_version': 'Kernel', 'container_runtime_version': 'Container runtime', 'kubelet_version': 'Kubelet'}}},
                      {'id': 'sortBy', 'options': {'sort': [{'field': 'Node'}]}}],
  'fieldConfig': {'defaults': {'custom': {'align': 'auto', 'filterable': True}, 'noValue': '-'}, 'overrides': [
      col('Reboot needed', [CT, {'id': 'mappings', 'value': [{'type': 'value', 'options': {'0': {'text': 'no', 'color': 'green'}, '1': {'text': 'YES', 'color': 'orange'}}}]}, {'id': 'custom.width', 'value': 135}]),
      col('Waiting since', [{'id': 'unit', 'value': 'dateTimeAsIso'}, {'id': 'custom.width', 'value': 160}]),
      col('Uptime', [{'id': 'unit', 'value': 'dtdurations'}, {'id': 'decimals', 'value': 0}, {'id': 'custom.width', 'value': 110}])]},
  'options': {'showHeader': True, 'cellHeight': 'sm', 'footer': {'show': False, 'reducer': ['sum'], 'fields': ''}}})
P.append({'id': nid(), 'type': 'table', 'title': 'Component versions (running pods)', 'datasource': DS, 'gridPos': {'x': 14, 'y': y, 'w': 10, 'h': 12},
  'description': 'Image version of each platform component, from the pods running now. A component listed twice is running two versions (normal only mid-upgrade). Same as the Component Versions table in the health email.',
  'targets': [T('count by (namespace, component, version) (label_replace(label_replace(kube_pod_container_info{image=~"' + IMG + '"}, '
                '"component", "$2", "image", "(.*/)?([^/:@]+)(:[^@]*)?(@.*)?"), "version", "$1", "image", "[^@]*:([^:/@]+)(@.*)?"))', 'A', True)],
  'transformations': [{'id': 'organize', 'options': {'excludeByName': {'Time': True},
                        'indexByName': {'component': 0, 'version': 1, 'namespace': 2, 'Value': 3},
                        'renameByName': {'component': 'Component', 'version': 'Version', 'namespace': 'Namespace', 'Value': 'Pods'}}},
                      {'id': 'sortBy', 'options': {'sort': [{'field': 'Component'}]}}],
  'fieldConfig': {'defaults': {'custom': {'align': 'auto', 'filterable': True}, 'noValue': '-'}, 'overrides': [col('Pods', [{'id': 'custom.width', 'value': 70}])]},
  'options': {'showHeader': True, 'cellHeight': 'sm', 'footer': {'show': False, 'reducer': ['sum'], 'fields': ''}}})
y += 12
H = y

if __name__ == '__main__' and '--print' in sys.argv:
    print(json.dumps(P)); sys.exit()
code, r = api(f'/api/dashboards/uid/{UID}')
if code != 200: sys.exit(f'{UID} not found (HTTP {code})')
bk = os.path.expanduser('~/grafana-guides/backup'); os.makedirs(bk, exist_ok=True)
json.dump(r, open(f"{bk}/{UID}-{time.strftime('%Y%m%d-%H%M')}.json", 'w'))
d = r['dashboard']
old = [p for p in d['panels'] if LO <= (p.get('id') or 0) <= HI]
keep = [p for p in d['panels'] if p not in old]
ds = next((p['datasource'] for p in keep if isinstance(p.get('datasource'), dict) and p['datasource'].get('type') == 'prometheus'), None)
if ds:
    for p in P:
        if 'datasource' in p: p['datasource'] = ds
        for t in p.get('targets', []): t['datasource'] = ds
# 1. close the gap left by an earlier copy of this section (re-run)
if old:
    oy0 = min(p['gridPos']['y'] for p in old); oh = max(p['gridPos']['y'] + p['gridPos']['h'] for p in old) - oy0
    for p in keep:
        if p['gridPos']['y'] >= oy0: p['gridPos']['y'] -= oh
# 2. place it straight after the Summary section: at the next row below the "Summary" row (or at the end)
rows = sorted([p for p in keep if p.get('type') == 'row'], key=lambda p: p['gridPos']['y'])
summ = next((p for p in rows if 'summary' in (p.get('title') or '').lower()), None)
end = max([p['gridPos']['y'] + p['gridPos']['h'] for p in keep] + [0])
if summ:
    nxt = [p['gridPos']['y'] for p in rows if p['gridPos']['y'] > summ['gridPos']['y']]
    y0 = min(nxt) if nxt else end
else:
    print('No "Summary" row found - adding the section at the bottom'); y0 = end
for p in keep:
    if p['gridPos']['y'] >= y0: p['gridPos']['y'] += H
for p in P: p['gridPos']['y'] += y0
d['panels'] = sorted(keep + P, key=lambda p: (p['gridPos']['y'], p['gridPos']['x']))
code, res = api('/api/dashboards/db', {'dashboard': d, 'folderUid': r['meta'].get('folderUid', ''), 'overwrite': False, 'message': 'Node reboots and versions section'})
print(f'{UID}: {code} {res.get("status", res.get("message"))} - {len(P)} panels added after the Summary section')

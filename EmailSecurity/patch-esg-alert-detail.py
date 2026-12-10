#!/usr/bin/env python3
"""Adds detail to security alert emails.
 1. EsgThreatSpike (PrometheusRule cabi-esg-alerts): the email now lists who was targeted, who sent it, the subjects
    and the detection types from the last hour (read live from esg_recent_threat when the alert fires).
 2. Alert email template (prom-stack-email.yaml): security alerts link to their own dashboard instead of
    "Kubernetes Health" - Esg -> Email security, Heimdal, Nessus, KEV, FortiGate/FortiSwitch -> Network, Linux.
Dry run by default; --apply backs up and saves. Step 2 then needs a helm upgrade (printed at the end).
   python3 patch-esg-alert-detail.py [--apply] [--email ~/prom-stack-email.yaml]"""
import json, os, shutil, subprocess, sys, time
APPLY = '--apply' in sys.argv
EMAIL = os.path.expanduser(sys.argv[sys.argv.index('--email') + 1] if '--email' in sys.argv else '~/prom-stack-email.yaml')
ts = time.strftime('%Y%m%d-%H%M')

# ---------------- 1. EsgThreatSpike description ----------------
R = 'esg_recent_threat{job="esg"} > time() - 3600'
def top(by, n, fmt):
    return '{{ range query `topk(%d, count by (%s) (%s))` }}%s · {{ end }}' % (n, by, R, fmt)
CNT = '({{ .Value | printf "%.0f" }})'
DESC = ('Targeted: ' + top('recipient', 8, '{{ .Labels.recipient }} ' + CNT) +
        '| From: ' + top('sender', 5, '{{ .Labels.sender }} ' + CNT) +
        '| Subjects: ' + top('subject', 3, '"{{ .Labels.subject }}" ' + CNT) +
        '| Detections: ' + top('result', 5, '{{ .Labels.result }} ' + CNT) +
        '| Next: open Email security > Recent threats; search the gateway for the same sender or subject and check '
        'none were delivered. Anyone who clicked a link: reset their password and revoke sessions in Entra.')
rule = json.loads(subprocess.check_output(['kubectl', '-n', 'monitoring', 'get', 'prometheusrule', 'cabi-esg-alerts', '-o', 'json']))
found = False
for g in rule['spec']['groups']:
    for r in g['rules']:
        if r.get('alert') == 'EsgThreatSpike':
            found = True
            old = r.setdefault('annotations', {}).get('description', '')
            print('EsgThreatSpike description\n  old: ' + old[:160] + ('...' if len(old) > 160 else '') + '\n  new: ' + DESC[:160] + '...')
            r['annotations']['description'] = DESC
if not found: sys.exit('EsgThreatSpike not found in cabi-esg-alerts - nothing changed')
for k in ('resourceVersion', 'uid', 'creationTimestamp', 'generation', 'managedFields'): rule['metadata'].pop(k, None)
rule['metadata'].get('annotations', {}).pop('kubectl.kubernetes.io/last-applied-configuration', None)

# ---------------- 2. dashboard links in the email template ----------------
URL, NAME = 'https://internal-grafana.cabi.org/d/', []
MAP = [('^Esg', 'cabi-email-security', 'Email security'), ('^Heimdal', 'cabi-heimdal', 'Heimdal Patching'),
       ('^Nessus', 'cabi-nessus', 'Nessus'), ('^(Kev|KEV)', 'cabi-kev', 'CISA KEV'),
       ('^(FortiGate|Fortigate|FortiSwitch)', 'cabi-network-hq', 'Network'), ('^Linux', 'cabi-linux', 'Linux Servers')]
src = open(EMAIL).read() if os.path.exists(EMAIL) else None
new = src
if src is None:
    print(f'\n{EMAIL} not found - email links not changed (use --email PATH)')
elif 'cabi-email-security' in src:
    print('\nEmail template links: already done')
else:
    tail_url = '{{ else }}' + URL + 'cabi-k8s-health{{ end }}{{ end }}'
    tail_name = '{{ else }}Kubernetes Health{{ end }}{{ end }}'
    if tail_url not in src or tail_name not in src:
        print('\nEmail template: could not find the end of cabi.dashurl / cabi.dashname - links not changed'); new = src
    else:
        add_url = ''.join('{{ else if match "%s" $a }}%s%s' % (rx, URL, uid) for rx, uid, _ in MAP)
        add_name = ''.join('{{ else if match "%s" $a }}%s' % (rx, nm) for rx, _, nm in MAP)
        new = src.replace(tail_url, add_url + tail_url, 1).replace(tail_name, add_name + tail_name, 1)
        print('\nEmail template: adds dashboard links for ' + ', '.join(nm for _, _, nm in MAP))

if not APPLY:
    print('\nDry run - nothing changed. Run again with --apply.'); sys.exit()
bk = os.path.expanduser('~/grafana-guides/backup'); os.makedirs(bk, exist_ok=True)
subprocess.run(f'kubectl -n monitoring get prometheusrule cabi-esg-alerts -o yaml > {bk}/cabi-esg-alerts-{ts}.yaml', shell=True, check=True)
p = subprocess.run(['kubectl', 'apply', '-f', '-'], input=json.dumps(rule).encode(), capture_output=True)
print('cabi-esg-alerts: ' + (p.stdout or p.stderr).decode().strip())
if src is not None and new != src:
    shutil.copy(EMAIL, f'{EMAIL}.bak-{ts}'); open(EMAIL, 'w').write(new)
    print(f'{EMAIL} saved (backup {EMAIL}.bak-{ts}). Now load it into Alertmanager:\n'
          '  helm get values prom-stack -n monitoring > prom-stack-current-values.yaml\n'
          '  helm upgrade prom-stack prometheus-community/kube-prometheus-stack --version 82.10.3 -n monitoring \\\n'
          f'    -f prom-stack-current-values.yaml -f {EMAIL}')

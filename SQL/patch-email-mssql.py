#!/usr/bin/env python3
"""Adds SQL Server (DBA POC) alert routing to ~/prom-stack-email.yaml:
  - route: alerts labelled team=dba -> receiver dba-email (critical AND warning emailed, daily reminder)
  - receiver dba-email: the DBA team's addresses (+ you)
  - alert emails: "Open SQL Server dashboard" button for Mssql* alerts, footer says "SQL Server (DBA) alert list"
Usage (on kubernetes-master-01):
  python3 ~/scripts/sql/patch-email-mssql.py --to "dba1@cabi.org, dba2@cabi.org, s.evans@cabi.org"
  then the helm upgrade command it prints. Safe to re-run (only updates the address list the second time).
"""
import argparse, os, re, shutil, sys, time
ap = argparse.ArgumentParser()
ap.add_argument('--to', required=True, help='comma-separated email addresses for SQL Server alerts')
ap.add_argument('--file', default=os.path.expanduser('~/prom-stack-email.yaml'))
a = ap.parse_args()
src = open(a.file).read()
s = src

def sub_once(old, new, what):
    global s
    if new in s: return
    if old not in s: sys.exit(f"Could not find the place for: {what} - has prom-stack-email.yaml changed? Nothing written.")
    s = s.replace(old, new, 1)

# dashboard button / name in the email
sub_once('https://internal-grafana.cabi.org/d/cabi-windows{{ else if match "^(Veeam',
         'https://internal-grafana.cabi.org/d/cabi-windows{{ else if match "^Mssql" $a }}https://internal-grafana.cabi.org/d/cabi-sqlserver{{ else if match "^(Veeam',
         'dashboard link')
sub_once('Windows Server Health{{ else if match "^(Veeam',
         'Windows Server Health{{ else if match "^Mssql" $a }}SQL Server{{ else if match "^(Veeam',
         'dashboard name')
sub_once('{{ else if eq .Receiver "infra-email" }}infrastructure',
         '{{ else if eq .Receiver "infra-email" }}infrastructure{{ else if eq .Receiver "dba-email" }}SQL Server (DBA)',
         'email footer')
# route (before the security routes, after the "never emailed" routes)
sub_once('        # ---- Security',
         "        # ---- SQL Server (DBA POC) - alerts labelled team=dba, warnings and critical emailed straight away\n"
         "        - receiver: dba-email\n"
         "          matchers: ['team = dba']\n"
         "        # ---- Security",
         'route')
# receiver
to = ", ".join(x.strip() for x in a.to.split(',') if x.strip())
if 'name: dba-email' in s:
    s = re.sub(r'(- name: dba-email\n        email_configs:\n          - to: )"[^"]*"', lambda m: f'{m.group(1)}"{to}"', s)
else:
    sub_once('      - name: security-email',
             '      - name: dba-email\n'
             '        email_configs:\n'
             f'          - to: "{to}"\n'
             '            send_resolved: true\n'
             '            headers:\n'
             "              Subject: '[SQL] {{ template \"cabi.subject\" . }}'\n"
             "            html: '{{ template \"cabi.html\" . }}'\n"
             '      - name: security-email',
             'receiver')
if s == src:
    print("No change needed."); sys.exit(0)
bak = f"{a.file}.bak-{time.strftime('%Y%m%d-%H%M')}"
shutil.copy2(a.file, bak)
open(a.file, 'w').write(s)
print(f"Updated {a.file} (backup {bak}). SQL Server alerts go to: {to}")
print("Apply with the same values files as before (keeps the chart version):")
print("  cd ~ && helm upgrade prom-stack prometheus-community/kube-prometheus-stack -n monitoring \\\n"
      "    --version $(helm list -n monitoring -f '^prom-stack$' -o json | jq -r '.[0].chart' | sed 's/.*-//') \\\n"
      "    -f prom-stack-values.yaml -f prom-stack-email.yaml -f prom-stack-scrapeconfig.yaml")

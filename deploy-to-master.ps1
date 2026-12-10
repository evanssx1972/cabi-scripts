<#
  deploy-to-master.ps1 - copies the latest Grafana files from C:\scripts to kubernetes-master-01 and runs the steps there.
  Run from PowerShell on this PC:   powershell -ExecutionPolicy Bypass -File C:\scripts\deploy-to-master.ps1
  Optional:  -Only meraki   (just the Meraki collector)   -Only hubs   (just republish the hubs)
  Uses your normal ssh / scp login to its@kubernetes-master-01 (you may be asked for the password twice).
#>
param([ValidateSet('all', 'meraki', 'hubs')] [string] $Only = 'all')
$ErrorActionPreference = 'Stop'
$M = 'its@kubernetes-master-01'
function Step($t) { Write-Host "`n== $t" -ForegroundColor Cyan }

if ($Only -in 'all', 'meraki') {
    Step 'Copying Meraki collector files'
    ssh $M 'mkdir -p ~/meraki'
    scp C:\scripts\Meraki\meraki-metrics.py C:\scripts\Meraki\meraki-alerts.yaml C:\scripts\Meraki\meraki-collector.yaml C:\scripts\Meraki\install-meraki-collector.sh "${M}:~/meraki/"
}
if ($Only -in 'all', 'hubs') {
    Step 'Copying hub files'
    scp C:\scripts\Hubs\cabi_dash.py C:\scripts\Hubs\publish_hubs.py C:\scripts\Hubs\worldmap.py C:\scripts\Hubs\sites.yaml "${M}:~/hubs/"
    scp C:\scripts\Hubs\hubs\soc.py C:\scripts\Hubs\hubs\noc.py C:\scripts\Hubs\hubs\health.py "${M}:~/hubs/hubs/"
}

# everything below runs on the master in one ssh session
$remote = @'
set -u
if [ "$ONLY" = all ] || [ "$ONLY" = meraki ]; then
  echo "== Meraki: test run (what the collector sees - nothing pushed)"
  cd ~/meraki && sed -i 's/\r$//' *.py *.sh *.yaml && chmod +x install-meraki-collector.sh
  ./install-meraki-collector.sh --test 2>&1 | grep -E "^meraki_(security|ips|malware|inbound|firmware_info|admins|license|login|config)|metrics,|WARN" | cut -c1-200 | head -40
  echo "== Meraki: load the new collector and alerts"
  ./install-meraki-collector.sh --update && kubectl apply -f meraki-alerts.yaml
fi
if [ "$ONLY" = all ] || [ "$ONLY" = hubs ]; then
  echo "== Hubs: publish SOC, NOC and Service Health"
  cd ~/hubs && sed -i 's/\r$//' *.py hubs/*.py sites.yaml
  git add -A && git commit -qm "Deploy from PC $(date +%F\ %H:%M)" || true
  set -a; . ~/.config/cabi/grafana.env; set +a
  kubectl -n monitoring port-forward svc/grafana 3000:80 >/dev/null 2>&1 & PF=$!; sleep 3
  export GRAFANA_URL=http://127.0.0.1:3000
  for h in soc noc health; do python3 publish_hubs.py $h --apply 2>&1 | grep -E "Updated|ERROR|Traceback|Error"; done
  kill $PF
fi
echo "== Done"
'@
Step "Running on the master ($Only)"
($remote -replace "`r", '') | ssh $M "ONLY=$Only bash -s"

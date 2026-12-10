<#
.SYNOPSIS
    One-off setup of the IT Operations work plan dashboard in the on-prem Grafana (manual-refresh version).

.DESCRIPTION
    From your PC, with kubectl pointed at the ON-PREM cluster:
      1. checks Grafana has the Infinity plugin (reads CSV over HTTP) - tells you how to add it if not
      2. deploys workplan-files: a tiny read-only web server inside the cluster that serves the CSVs to Grafana only
      3. adds the "Work plan (CSV)" data source and the dashboard (picked up by the Grafana sidecars)
    Safe to re-run (e.g. after changing workplan-dashboard.json). Then run Publish-WorkPlan.ps1 to load data.

.EXAMPLE
    .\Install-WorkPlanDashboard.ps1
.EXAMPLE
    .\Install-WorkPlanDashboard.ps1 -Context onprem-admin@kubernetes
.EXAMPLE
    .\Install-WorkPlanDashboard.ps1 -Remove        # take it all out again
#>
[CmdletBinding()]
param(
    [string] $Context,
    [string] $Namespace = 'monitoring',
    [switch] $Remove,
    [switch] $Force
)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$utf8 = New-Object Text.UTF8Encoding($false)

$kubectl = (Get-Command kubectl -ErrorAction SilentlyContinue).Source
if (-not $kubectl) { foreach ($p in 'C:\Tools\kubectl.exe', 'C:\Scripts\kubectl.exe') { if (Test-Path $p) { $kubectl = $p; break } } }
if (-not $kubectl) { throw 'kubectl not found (winget install Kubernetes.kubectl).' }
$k = @(); if ($Context) { $k = @('--context', $Context) }
function Kube { & $kubectl @k @args; if ($LASTEXITCODE -ne 0) { throw "kubectl $($args -join ' ') failed (exit $LASTEXITCODE)" } }
# read-only queries whose errors just mean "not there" (Windows PowerShell 5.1 turns redirected stderr into errors under 'Stop')
function KubeQuiet { $ErrorActionPreference = 'Continue'; & $kubectl @k @args 2>$null }

$ctx = if ($Context) { $Context } else { KubeQuiet config current-context }
if (-not $ctx) { throw 'kubectl has no current context - pass -Context <on-prem context>.' }
if (-not $Force -and -not $Context) {
    if ((Read-Host "Use kubectl context '$ctx' (must be the ON-PREM cluster with internal-grafana)? Y/N") -notmatch '^[Yy]') { return }
}

if ($Remove) {
    foreach ($o in 'deployment/workplan-files', 'service/workplan-files', 'networkpolicy/workplan-files', 'configmap/workplan-data',
                   'configmap/workplan-grafana-datasource', 'configmap/workplan-grafana-dashboard') {
        KubeQuiet -n $Namespace delete $o --ignore-not-found
    }
    Write-Host 'Removed.' -ForegroundColor Green; return
}

function Apply-Json($obj, [string] $name) {
    $f = Join-Path ([IO.Path]::GetTempPath()) "$name.json"
    [IO.File]::WriteAllText($f, ($obj | ConvertTo-Json -Depth 8), $utf8)
    try { Kube apply --server-side --force-conflicts --field-manager=install-workplan -f $f } finally { Remove-Item $f -Force -ErrorAction SilentlyContinue }
}

# 1. Grafana + Infinity plugin
Write-Host '== Grafana' -ForegroundColor Cyan
$gpod = KubeQuiet -n $Namespace get pod -l app.kubernetes.io/name=grafana -o jsonpath='{.items[0].metadata.name}'
if (-not $gpod) { throw "No Grafana pod (label app.kubernetes.io/name=grafana) in namespace $Namespace - is this the on-prem cluster?" }
$containers = KubeQuiet -n $Namespace get pod $gpod -o jsonpath='{.spec.containers[*].name}'
Write-Host "  pod $gpod ($containers)"
$plugins = KubeQuiet -n $Namespace exec $gpod -c grafana -- ls /var/lib/grafana/plugins
if ($plugins -match 'yesoreyeram-infinity-datasource') { Write-Host '  Infinity plugin: installed' -ForegroundColor Green }
else {
    Write-Warning @'
The Infinity plugin is not installed, so the dashboard will show "plugin not found" until it is.
Add it to the Grafana section of your kube-prometheus-stack values (prom-stack-values.yaml) on kubernetes-master-01:

  grafana:
    plugins:
      - yesoreyeram-infinity-datasource

then re-run your usual helm upgrade for prom-stack (it restarts Grafana once). Everything else is set up now.
'@
}
if ($containers -notmatch 'sc-dashboard')  { Write-Warning 'No dashboard sidecar - import workplan-dashboard.json by hand (Dashboards > New > Import).' }
if ($containers -notmatch 'sc-datasource') { Write-Warning 'No data source sidecar - add an Infinity data source by hand, uid cabi-workplan-csv.' }

# 2. CSV web server
Write-Host '== workplan-files (serves the CSVs to Grafana inside the cluster)' -ForegroundColor Cyan
Kube apply --server-side --force-conflicts --field-manager=install-workplan -f (Join-Path $here 'workplan-files.yaml')

# 3. data source + dashboard
Write-Host '== Grafana data source and dashboard' -ForegroundColor Cyan
$dsYaml = @'
apiVersion: 1
datasources:
  - name: Work plan (CSV)
    uid: cabi-workplan-csv
    type: yesoreyeram-infinity-datasource
    access: proxy
    editable: false
    jsonData:
      allowedHosts:
        - http://workplan-files.monitoring.svc:8080
'@
Apply-Json ([ordered]@{ apiVersion = 'v1'; kind = 'ConfigMap'
    metadata = [ordered]@{ name = 'workplan-grafana-datasource'; namespace = $Namespace; labels = @{ grafana_datasource = '1' } }
    data = @{ 'workplan-datasource.yaml' = $dsYaml } }) 'workplan-datasource'
$dash = [IO.File]::ReadAllText((Join-Path $here 'workplan-dashboard.json'), $utf8)
Apply-Json ([ordered]@{ apiVersion = 'v1'; kind = 'ConfigMap'
    metadata = [ordered]@{ name = 'workplan-grafana-dashboard'; namespace = $Namespace; labels = @{ grafana_dashboard = '1' }; annotations = @{ grafana_folder = 'CABI' } }
    data = @{ 'workplan-dashboard.json' = $dash } }) 'workplan-dashboard'

# 4. data present?
$hasData = KubeQuiet -n $Namespace get configmap workplan-data -o name
Write-Host ''
if ($hasData) { Write-Host 'Done. Dashboard: https://internal-grafana.cabi.org/d/cabi-workplan' -ForegroundColor Green }
else { Write-Host 'Done. Now load the data: .\Publish-WorkPlan.ps1   (the dashboard is empty until the first publish)' -ForegroundColor Green }

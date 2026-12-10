<#
.SYNOPSIS
    Scheduled-task wrapper: collect inventory -> build EOL catalogue -> publish to Grafana. Logs to .\logs.
    Publish modes:
      Kubernetes - pushes eol-catalogue.json (and the dashboard) as ConfigMaps into the cluster running Grafana
      Folder     - copies eol-catalogue.json to a web folder (e.g. IIS)
#>
$ErrorActionPreference = 'Stop'

# ---------------- settings ----------------
$Root          = $PSScriptRoot                         # e.g. C:\scripts\EOL
$PublishMode   = 'Kubernetes'                          # 'Kubernetes' or 'Folder'
$GrafanaKubeconfig = Join-Path $Root 'eol-publisher.yaml'  # publish-only key for the ON-PREM cluster (setup-eol-on-master.sh)
$GrafanaNs     = 'monitoring'                          # namespace of Grafana + the eol-catalogue web pod
# The on-prem Grafana has no dashboard sidecar: the dashboard is imported once by setup-eol-on-master.sh.
# To change it later, edit in Grafana, export, and re-run that script.
$PublishPath   = 'C:\inetpub\wwwroot\eol'              # only for PublishMode = 'Folder'
$SshUser       = 'svc_inventory'                       # Linux account with your SSH public key
$LinuxHosts    = Join-Path $Root 'linux-hosts.txt'     # one host per line; delete the file to skip Linux
$KubeCtx       = @('all')                              # clusters to inventory, e.g. @('aks-prod','aks-dev'); @() to skip
$Proxy         = ''                                    # e.g. 'http://proxy.cabi.org:8080' if needed
# ------------------------------------------

function Publish-ConfigMap([string] $Name, [string] $Key, [string] $File, [hashtable] $Labels = @{}, [hashtable] $Annotations = @{}) {
    # Build the manifest as JSON and apply it server-side. This avoids PowerShell pipe encoding issues and
    # the 256 KB last-applied annotation limit.
    $cm = [ordered]@{
        apiVersion = 'v1'; kind = 'ConfigMap'
        metadata   = [ordered]@{ name = $Name; namespace = $GrafanaNs; labels = $Labels; annotations = $Annotations }
        data       = @{ $Key = [System.IO.File]::ReadAllText($File) }
    }
    $tmp = Join-Path $env:TEMP "$Name.json"
    [System.IO.File]::WriteAllText($tmp, ($cm | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))
    & kubectl --kubeconfig $GrafanaKubeconfig apply --server-side --force-conflicts --field-manager eol-catalogue -f $tmp
    if ($LASTEXITCODE -ne 0) { throw "kubectl apply failed for ConfigMap $Name" }
    Remove-Item $tmp -Force
}

$logDir = Join-Path $Root 'logs'; New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$stamp  = Get-Date -Format 'yyyyMMdd-HHmm'
Start-Transcript -Path (Join-Path $logDir "run-$stamp.log") | Out-Null
try {
    $inv = Join-Path $Root 'lifecycle-inventory.csv'
    $collect = @{ FromAD = $true; IncludeClients = $true; OutFile = $inv }
    if (Test-Path $LinuxHosts) { $collect.LinuxHostFile = $LinuxHosts; $collect.SshUser = $SshUser }
    if ($KubeCtx)              { $collect.KubeContexts = $KubeCtx }
    & (Join-Path $Root 'Get-LifecycleInventory.ps1') @collect

    $build = @{ XensamExport = $inv; OutputPath = (Join-Path $Root 'output') }
    if ($Proxy) { $build.Proxy = $Proxy }
    & (Join-Path $Root 'Build-EolCatalogue.ps1') @build

    $json = Join-Path $Root 'output\eol-catalogue.json'
    if ($PublishMode -eq 'Kubernetes') {
        if (-not (Test-Path $GrafanaKubeconfig)) {
            throw "Publish-only key not found: $GrafanaKubeconfig. Make it on kubernetes-master-01 with setup-eol-on-master.sh and copy it here."
        }
        if ((Get-Item $json).Length -gt 900KB) { throw "eol-catalogue.json is over 900 KB - too big for a ConfigMap." }
        Publish-ConfigMap -Name 'eol-catalogue-data' -Key 'eol-catalogue.json' -File $json -Labels @{ 'app.kubernetes.io/name' = 'eol-catalogue' }
        Write-Host "Published to the on-prem cluster, ConfigMap $GrafanaNs/eol-catalogue-data"
    } else {
        New-Item -ItemType Directory -Force -Path $PublishPath | Out-Null
        Copy-Item $json $PublishPath -Force
        Write-Host "Published to $PublishPath"
    }
} catch {
    Write-Error "EOL catalogue run failed: $_"
    exit 1
} finally {
    Get-ChildItem $logDir -Filter 'run-*.log' | Sort-Object LastWriteTime -Descending | Select-Object -Skip 30 | Remove-Item -Force
    Stop-Transcript | Out-Null
}

# C:\scripts\k8s\aks-tools.ps1 - short commands for checking the AKS cluster from a Windows PC
# Loaded from your PowerShell profile. Type  aks-help  to see the list.
# Everything is READ-ONLY except aks-setup / aks-login, which only change files on YOUR PC
# (your Azure sign-in and your local kubeconfig) - never the cluster.
# Works in Windows PowerShell 5.1 and PowerShell 7.

$global:AksToolsConfigFile = Join-Path $HOME '.aks-tools.json'
$global:AksToolsConfig = $null

function aksHead([string]$t) { Write-Host ""; Write-Host "===== $t =====" -ForegroundColor Cyan }
function aksBad([string]$t)  { Write-Host $t -ForegroundColor Red }
function aksGood([string]$t) { Write-Host $t -ForegroundColor Green }
function aksWarn([string]$t) { Write-Host $t -ForegroundColor Yellow }

function aksConfig {
    if ($global:AksToolsConfig) { return $global:AksToolsConfig }
    if (-not (Test-Path $global:AksToolsConfigFile)) {
        aksBad "AKS tools not set up yet - run:  aks-setup"
        return $null
    }
    $global:AksToolsConfig = Get-Content $global:AksToolsConfigFile -Raw | ConvertFrom-Json
    return $global:AksToolsConfig
}

# kubectl, always pinned to the AKS context so it can never touch another cluster by mistake
function aksk {
    $c = aksConfig; if (-not $c) { return }
    & kubectl --context $c.Context --request-timeout=30s @args
}
# Returns parsed JSON, or $null if kubectl failed (so a failure is never reported as "all healthy")
function aksj {
    $out = aksk @args -o json
    $rc = $LASTEXITCODE
    if ($rc -ne 0) { $global:AksLastKubectlFailed = $true; return $null }
    $txt = ($out | Out-String).Trim()
    if (-not $txt.StartsWith('{')) { $global:AksLastKubectlFailed = $true; return $null }
    return ($txt | ConvertFrom-Json)
}
function aksUnknown([string]$what) { aksBad "UNKNOWN - could not query the cluster for $what (see 'Cluster API access' above)" }

# One quick check that kubectl can actually reach the API server. Prints the reason and a hint if not.
function aks-reach {
    aksHead "Cluster API access (kubectl)"
    $c = aksConfig; if (-not $c) { return $false }
    $msg = (& kubectl --context $c.Context --request-timeout=20s get --raw /readyz 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -eq 0) { aksGood "API server reachable (readyz: $msg)"; return $true }
    aksBad "kubectl CANNOT reach the cluster - all in-cluster checks below are SKIPPED, not healthy."
    aksBad $msg
    if ($msg -match 'kubelogin.*Access is denied') {
        aksWarn "kubelogin.exe was blocked from running (application control / antivirus / file permissions)."
        aksWarn "Check: & `"$((Get-Command kubelogin -ErrorAction SilentlyContinue).Source)`" --version"
    } elseif ($msg -match 'kubelogin|token|login|expired|AADSTS') {
        aksWarn "Looks like a sign-in problem - try: aks-login"
    }
    return $false
}
function aksaz {
    $out = & az @args -o json 2>$null
    if ($LASTEXITCODE -eq 0 -and $out) { return ($out | Out-String | ConvertFrom-Json) }
}

function aks-help {
@"
AKS checks (read-only)
  aks-health            everything below in one report
  aks-reach             can kubectl reach the API server? (and why not)
  aks-cluster           cluster state, Kubernetes version, node pools (from Azure)
  aks-upgrades          available Kubernetes + node image upgrades
  aks-activity [hours]  Azure activity log for the cluster, last 24h (who did what)
  aks-nodes             nodes: Ready? cordoned? pods vs limit, CPU/memory
  aks-problems          pods that aren't Running/Completed or not ready
  aks-stuck             pods stuck Terminating > 10 min
  aks-workloads         deployments / statefulsets / daemonsets not fully ready
  aks-events [mins]     warning events, last 30 min
  aks-storage           PVCs not Bound
  aks-certs             cert-manager certificates not Ready
  aks-ns                namespaces and pod counts

Setup (changes only YOUR PC)
  aks-setup             pick the cluster (once), saves to $($global:AksToolsConfigFile)
  aks-login             sign in to Azure again + refresh cluster credentials
"@ | Write-Host
}

function aks-setup {
    foreach ($tool in 'az','kubectl') {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            aksBad "'$tool' is not installed."
            if ($tool -eq 'az') { Write-Host "Install Azure CLI:  winget install -e --id Microsoft.AzureCLI   (then open a new PowerShell window)" }
            else { Write-Host "Install kubectl + kubelogin:  az aks install-cli   (then open a new PowerShell window)" }
            return
        }
    }
    $acct = aksaz account show
    if (-not $acct) { Write-Host "Signing in to Azure..."; az login | Out-Null; $acct = aksaz account show }
    Write-Host "Signed in as $($acct.user.name)"

    $subs = @(aksaz account list)
    $clusters = @()
    foreach ($s in $subs) {
        $list = aksaz aks list --subscription $s.id --query "[].{name:name, rg:resourceGroup, location:location, version:currentKubernetesVersion}"
        foreach ($c in @($list)) { if ($c) { $clusters += [pscustomobject]@{ Sub=$s.name; SubId=$s.id; Name=$c.name; RG=$c.rg; Location=$c.location; Version=$c.version } } }
    }
    if ($clusters.Count -eq 0) { aksBad "No AKS clusters visible to $($acct.user.name). You may need Reader access on the subscription."; return }

    for ($i = 0; $i -lt $clusters.Count; $i++) {
        $c = $clusters[$i]; Write-Host ("[{0}] {1}  (resource group {2}, {3}, v{4}, subscription '{5}')" -f ($i+1), $c.Name, $c.RG, $c.Location, $c.Version, $c.Sub)
    }
    $pick = 1
    if ($clusters.Count -gt 1) { $pick = [int](Read-Host "Which number is the cluster to monitor") }
    $c = $clusters[$pick - 1]

    Write-Host "Getting credentials for $($c.Name) (adds it to your kubeconfig on this PC)..."
    az aks get-credentials --subscription $c.SubId --resource-group $c.RG --name $c.Name --overwrite-existing | Out-Null
    if ($LASTEXITCODE -ne 0) { aksBad "get-credentials failed - you may need 'Azure Kubernetes Service Cluster User' role"; return }
    $ctx = (& kubectl config current-context)
    if (Get-Command kubelogin -ErrorAction SilentlyContinue) { kubelogin convert-kubeconfig -l azurecli 2>$null | Out-Null }

    $cfg = [pscustomobject]@{ SubscriptionId=$c.SubId; Subscription=$c.Sub; ResourceGroup=$c.RG; Name=$c.Name; Context=$ctx }
    $cfg | ConvertTo-Json | Set-Content $global:AksToolsConfigFile
    $global:AksToolsConfig = $cfg
    aksGood "Saved. Cluster '$($c.Name)', kubectl context '$ctx'."
    Write-Host "Test it with:  aks-nodes"
}

function aks-login {
    $c = aksConfig; if (-not $c) { return }
    az login | Out-Null
    az account set --subscription $c.SubscriptionId
    az aks get-credentials --subscription $c.SubscriptionId --resource-group $c.ResourceGroup --name $c.Name --overwrite-existing | Out-Null
    if (Get-Command kubelogin -ErrorAction SilentlyContinue) { kubelogin convert-kubeconfig -l azurecli 2>$null | Out-Null }
    aksGood "Signed in and credentials refreshed for $($c.Name)"
}

function aks-cluster {
    $c = aksConfig; if (-not $c) { return }
    aksHead "Cluster (Azure view)"
    $a = aksaz aks show --subscription $c.SubscriptionId -g $c.ResourceGroup -n $c.Name
    if (-not $a) { aksBad "Could not read the cluster from Azure - try aks-login"; return }
    $state = $a.provisioningState; $power = $a.powerState.code
    $line = "{0}  provisioning={1}  power={2}  Kubernetes v{3}  tier={4}" -f $a.name, $state, $power, $a.currentKubernetesVersion, $a.sku.tier
    if ($state -eq 'Succeeded' -and $power -eq 'Running') { aksGood $line } else { aksBad $line }
    Write-Host ("Auto-upgrade channel: {0}   Node OS upgrade channel: {1}" -f $a.autoUpgradeProfile.upgradeChannel, $a.autoUpgradeProfile.nodeOsUpgradeChannel)

    aksHead "Node pools"
    $a.agentPoolProfiles | ForEach-Object {
        $auto = if ($_.enableAutoScaling) { "autoscale $($_.minCount)-$($_.maxCount)" } else { "fixed" }
        [pscustomobject]@{
            Pool=$_.name; Mode=$_.mode; Nodes=$_.count; Size=$_.vmSize; Scaling=$auto; MaxPods=$_.maxPods
            Version=$_.currentOrchestratorVersion; State=$_.provisioningState; Power=$_.powerState.code; NodeImage=$_.nodeImageVersion
        }
    } | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
}

function aks-upgrades {
    $c = aksConfig; if (-not $c) { return }
    aksHead "Kubernetes version upgrades available"
    $u = aksaz aks get-upgrades --subscription $c.SubscriptionId -g $c.ResourceGroup -n $c.Name
    if ($u) {
        $cur = $u.controlPlaneProfile.kubernetesVersion
        $ups = @($u.controlPlaneProfile.upgrades | ForEach-Object { if ($_.isPreview) { "$($_.kubernetesVersion) (preview)" } else { $_.kubernetesVersion } })
        Write-Host "Current: $cur"
        if ($ups.Count) { aksWarn ("Available: " + ($ups -join ', ')) } else { aksGood "No newer version available" }
    }
    aksHead "Node image (OS) upgrades per pool"
    $pools = aksaz aks nodepool list --subscription $c.SubscriptionId -g $c.ResourceGroup --cluster-name $c.Name --query "[].name"
    foreach ($p in @($pools)) {
        $n = aksaz aks nodepool get-upgrades --subscription $c.SubscriptionId -g $c.ResourceGroup --cluster-name $c.Name --nodepool-name $p
        if ($n) { Write-Host ("{0}: latest node image {1}" -f $p, $n.latestNodeImageVersion) }
    }
    Write-Host "(Compare with NodeImage in aks-cluster. Upgrades are NOT run by these tools.)"
}

function aks-activity([int]$hours = 24) {
    $c = aksConfig; if (-not $c) { return }
    aksHead "Azure activity on the cluster, last $hours h (newest first)"
    $id = "/subscriptions/$($c.SubscriptionId)/resourceGroups/$($c.ResourceGroup)/providers/Microsoft.ContainerService/managedClusters/$($c.Name)"
    # --subscription matters: the activity log is searched in the CURRENT az subscription, so without it a
    # different default subscription silently returns nothing (shown as "No changes recorded")
    $raw = & az monitor activity-log list --subscription $c.SubscriptionId --resource-id $id --offset "$($hours)h" --max-events 200 -o json 2>$null
    if ($LASTEXITCODE -ne 0) { aksBad "UNKNOWN - could not read the activity log (try aks-login)"; return }
    $ev = $raw | Out-String | ConvertFrom-Json
    $rows = @($ev | Where-Object { $_.operationName.value -notmatch '/read$|listClusterUserCredential' } | ForEach-Object {
        [pscustomobject]@{ Time=$_.eventTimestamp; Operation=$_.operationName.localizedValue; Status=$_.status.value; Caller=$_.caller }
    })
    if ($rows.Count) { $rows | Select-Object -First 40 | Format-Table -AutoSize | Out-String -Width 220 | Write-Host } else { aksGood "No changes recorded" }
}

function aks-nodes {
    aksHead "Nodes"
    $nodes = aksj get nodes; if (-not $nodes) { aksUnknown "nodes"; return }
    $pods = aksj get pods -A --field-selector 'status.phase!=Succeeded,status.phase!=Failed'
    $count = @{}; foreach ($p in $pods.items) { $n = $p.spec.nodeName; if ($n) { $count[$n] = 1 + [int]$count[$n] } }
    $rows = foreach ($n in $nodes.items) {
        $ready = ($n.status.conditions | Where-Object type -eq 'Ready').status
        $press = ($n.status.conditions | Where-Object { $_.type -ne 'Ready' -and $_.status -eq 'True' } | ForEach-Object type) -join ','
        $limit = [int]$n.status.allocatable.pods; $used = [int]$count[$n.metadata.name]
        $st = 'NOT-READY'; if ($ready -eq 'True') { $st = 'Ready' }
        $sch = 'ok'; if ($n.spec.unschedulable) { $sch = 'CORDONED' }
        if (-not $press) { $press = '-' }
        [pscustomobject]@{
            Node=$n.metadata.name
            Status=$st
            Schedule=$sch
            Pods="$used/$limit"
            Pressure=$press
            Pool=$n.metadata.labels.'kubernetes.azure.com/agentpool'
            Version=$n.status.nodeInfo.kubeletVersion
        }
    }
    $rows | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
    aksHead "Node CPU / memory"
    aksk top nodes 2>$null
    if ($LASTEXITCODE -ne 0) { aksWarn "(metrics not available)" }
}

function aks-problems {
    aksHead "Pods not healthy"
    $pods = aksj get pods -A; if (-not $pods) { aksUnknown "pods"; return }
    $bad = foreach ($p in $pods.items) {
        $phase = $p.status.phase
        $cs = @(); if ($p.status.containerStatuses) { $cs = @($p.status.containerStatuses) }
        $ready = @($cs | Where-Object { $_.ready }).Count
        $reason = $phase
        foreach ($s in $cs) { if ($s.state.waiting) { $reason = $s.state.waiting.reason } elseif ($s.state.terminated -and $phase -ne 'Succeeded') { $reason = $s.state.terminated.reason } }
        if ($p.metadata.deletionTimestamp) { $reason = 'Terminating' }
        $restarts = ($cs | Measure-Object -Property restartCount -Sum).Sum
        if ($phase -eq 'Succeeded') { continue }
        if ($phase -ne 'Running' -or $ready -lt $cs.Count -or $reason -ne 'Running') {
            [pscustomobject]@{ Namespace=$p.metadata.namespace; Pod=$p.metadata.name; Reason=$reason; Ready="$ready/$($cs.Count)"; Restarts=$restarts; Node=$p.spec.nodeName }
        }
    }
    if ($bad) { $bad | Format-Table -AutoSize | Out-String -Width 220 | Write-Host } else { aksGood "All pods Running and ready" }
}

function aks-stuck {
    aksHead "Pods stuck Terminating > 10 min"
    $pods = aksj get pods -A; if (-not $pods) { aksUnknown "pods"; return }
    $now = [DateTime]::UtcNow
    $stuck = $pods.items | Where-Object { $_.metadata.deletionTimestamp -and ($now - ([DateTime]$_.metadata.deletionTimestamp).ToUniversalTime()).TotalMinutes -gt 10 } |
        ForEach-Object { "{0}/{1}  node={2}" -f $_.metadata.namespace, $_.metadata.name, $_.spec.nodeName }
    if ($stuck) { $stuck | Write-Host } else { aksGood "none" }
}

function aks-workloads {
    aksHead "Workloads not fully ready"
    $found = $false
    foreach ($kind in 'deployments','statefulsets') {
        $j = aksj get $kind -A
        if (-not $j) { aksUnknown $kind; return }
        foreach ($w in $j.items) {
            $want = [int]$w.spec.replicas; $have = [int]$w.status.readyReplicas
            if ($have -lt $want) { aksWarn ("{0,-12} {1}/{2}  ready {3}/{4}" -f $kind.TrimEnd('s'), $w.metadata.namespace, $w.metadata.name, $have, $want); $found = $true }
        }
    }
    $j = aksj get daemonsets -A
    if (-not $j) { aksUnknown "daemonsets"; return }
    foreach ($w in $j.items) {
        if ([int]$w.status.numberReady -lt [int]$w.status.desiredNumberScheduled) { aksWarn ("daemonset    {0}/{1}  ready {2}/{3}" -f $w.metadata.namespace, $w.metadata.name, $w.status.numberReady, $w.status.desiredNumberScheduled); $found = $true }
    }
    if (-not $found) { aksGood "All deployments, statefulsets and daemonsets fully ready" }
}

function aks-events([int]$mins = 30) {
    aksHead "Warning events, last $mins min"
    $ev = aksj get events -A --field-selector type=Warning; if (-not $ev) { aksUnknown "events"; return }
    $since = [DateTime]::UtcNow.AddMinutes(-$mins)
    $rows = foreach ($e in $ev.items) {
        $t = $e.lastTimestamp; if (-not $t) { $t = $e.eventTime }; if (-not $t) { $t = $e.metadata.creationTimestamp }
        $t = ([DateTime]$t).ToUniversalTime()
        if ($t -ge $since) {
            $msg = [string]$e.message; if ($msg.Length -gt 110) { $msg = $msg.Substring(0,110) }
            [pscustomobject]@{ Time=$t.ToString('HH:mm:ss'); Namespace=$e.metadata.namespace; Object="$($e.involvedObject.kind)/$($e.involvedObject.name)"; Reason=$e.reason; Message=$msg }
        }
    }
    if (-not $rows) { aksGood "none"; return }
    $rows | Sort-Object Time | Select-Object -Last 30 | Format-Table -AutoSize | Out-String -Width 250 | Write-Host
    Write-Host "Counts by reason:"
    $rows | Group-Object Reason | Sort-Object Count -Descending | ForEach-Object { "  {0,5}  {1}" -f $_.Count, $_.Name } | Write-Host
}

function aks-storage {
    aksHead "PVCs not Bound"
    $j = aksj get pvc -A; if (-not $j) { aksUnknown "PVCs"; return }
    $bad = $j.items | Where-Object { $_.status.phase -ne 'Bound' } | ForEach-Object { "{0}/{1}  {2}" -f $_.metadata.namespace, $_.metadata.name, $_.status.phase }
    if ($bad) { $bad | Write-Host } else { aksGood "All PVCs Bound ($(@($j.items).Count))" }
}

function aks-certs {
    aksHead "cert-manager certificates not Ready"
    $c = aksConfig; if (-not $c) { return }
    $err = $null
    $j = & kubectl --context $c.Context --request-timeout=30s get certificates.cert-manager.io -A -o json 2>&1 | ForEach-Object { if ($_ -is [System.Management.Automation.ErrorRecord]) { $err += "$_" } else { $_ } }
    if ($LASTEXITCODE -ne 0) {
        if ("$err" -match "doesn't have a resource type|the server doesn't have") { Write-Host "(cert-manager not installed on this cluster)" } else { aksUnknown "certificates" }
        return
    }
    if (-not $j) { Write-Host "(cert-manager not installed on this cluster)"; return }
    $j = $j | Out-String | ConvertFrom-Json
    $bad = foreach ($cert in $j.items) {
        $r = $cert.status.conditions | Where-Object type -eq 'Ready'
        if ($r.status -ne 'True') { "{0}/{1}  {2}: {3}" -f $cert.metadata.namespace, $cert.metadata.name, $r.reason, $r.message }
        elseif ($cert.status.notAfter -and ([DateTime]$cert.status.notAfter - [DateTime]::UtcNow).TotalDays -lt 14) { "{0}/{1}  expires {2}" -f $cert.metadata.namespace, $cert.metadata.name, $cert.status.notAfter }
    }
    if ($bad) { $bad | ForEach-Object { aksWarn $_ } } else { aksGood "All $(@($j.items).Count) certificates Ready, none expiring within 14 days" }
}

function aks-ns {
    aksHead "Namespaces and pod counts"
    $pods = aksj get pods -A; if (-not $pods) { aksUnknown "pods"; return }
    $pods.items | Group-Object { $_.metadata.namespace } | Sort-Object Name | ForEach-Object { "  {0,-35} {1,4} pods" -f $_.Name, $_.Count } | Write-Host
}

function aks-health {
    $c = aksConfig; if (-not $c) { return }
    Write-Host ("AKS health - {0} - {1:yyyy-MM-dd HH:mm} UTC" -f $c.Name, [DateTime]::UtcNow) -ForegroundColor White
    aks-cluster; aks-upgrades
    $ok = aks-reach
    if ($ok) {
        aks-nodes; aks-workloads; aks-problems; aks-stuck; aks-storage; aks-certs; aks-events 60
    } else {
        aksBad "Skipped: Nodes, CPU/memory, Workloads, Pods, Stuck pods, PVCs, Certificates, Events"
    }
    aks-activity 24
    Write-Host ""
    if ($ok) { aksGood "Report complete." } else { aksBad "REPORT INCOMPLETE - in-cluster health is UNKNOWN (kubectl could not connect)." }
}

Write-Host "AKS tools loaded - type aks-help" -ForegroundColor DarkGray

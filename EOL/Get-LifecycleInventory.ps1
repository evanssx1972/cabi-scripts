<#
.SYNOPSIS
    Collects the lifecycle-relevant software from Windows servers (and the OS of every
    domain computer) for the EOL catalogue. Use it instead of, or alongside, a Xensam export.

.DESCRIPTION
    This collects only what has its own lifecycle, not every installed package:
      * Operating system: edition, feature version (22H2 etc.) and build
      * .NET Framework (4.x release key, 3.5 SP1)
      * .NET / ASP.NET Core / Windows Desktop runtimes (5, 6, 8, 9, 10 ...), read from the dotnet shared folders
      * PowerShell 7
      * SQL Server instances (version + edition) and Exchange Server (2016 / 2019 / Subscription Edition)
      * FortiClient / FortiClient EMS on Windows
      * Linux OS (Ubuntu, RHEL, Rocky, Debian...) over SSH:   -LinuxHosts / -LinuxHostFile
      * Kubernetes / AKS control-plane and node versions:     -KubeContexts (kubectl)
      * Installed programs that match a lifecycle-relevant pattern (Java, Python, Node, Tomcat, Exchange, Veeam, ...)

    IIS, PowerShell 5.1, Hyper-V and other in-box roles have no separate lifecycle. They are supported for as long as
    the OS is, so the OS row covers them.

    When -FromAD is used, every enabled computer gets an OS row from its AD attributes, even if
    it can't be reached over WinRM. Only reachable servers are scanned for components.

    The output CSV (Computer, Product, Version, Publisher, Cycle, Source) goes straight into Build-EolCatalogue.ps1.

.EXAMPLE
    # All servers in AD, OS only for clients
    .\Get-LifecycleInventory.ps1 -FromAD -IncludeClients -OutFile .\lifecycle-inventory.csv
    .\Build-EolCatalogue.ps1 -XensamExport .\lifecycle-inventory.csv -OutputPath \\web01\eol

.EXAMPLE
    .\Get-LifecycleInventory.ps1 -ComputerName SQL01, WEB01, APP02

.EXAMPLE
    # Everything: AD (servers + clients), Linux hosts and all AKS clusters in your kubeconfig
    .\Get-LifecycleInventory.ps1 -FromAD -IncludeClients -LinuxHostFile .\linux-hosts.txt -SshUser svc_inventory -KubeContexts all
#>
[CmdletBinding(DefaultParameterSetName = 'List')]
param(
    [Parameter(ParameterSetName = 'List')]            [string[]] $ComputerName,
    [Parameter(ParameterSetName = 'AD', Mandatory)]   [switch]   $FromAD,
    [Parameter(ParameterSetName = 'AD')]              [string]   $SearchBase,
    [Parameter(ParameterSetName = 'AD')]              [switch]   $IncludeClients,
    [Parameter(ParameterSetName = 'AD')]              [int]      $ActiveWithinDays = 60,
    [string] $OutFile = (Join-Path $PWD 'lifecycle-inventory.csv'),
    [int]    $ThrottleLimit = 32,
    # Linux (Ubuntu, RHEL, Rocky...): host names, or a text file with one host per line. Uses OpenSSH with key auth.
    [string[]] $LinuxHosts,
    [string]   $LinuxHostFile,
    [string]   $SshUser,
    # Kubernetes / AKS: kubectl context names, or 'all' for every context in your kubeconfig
    [string[]] $KubeContexts,
    [pscredential] $Credential,
    [string] $InterestingSoftware = 'Java|JDK|JRE|Temurin|OpenJDK|Corretto|Python|Node\.js|PHP|Tomcat|Apache HTTP|nginx|OpenSSL|PostgreSQL|MySQL|MariaDB|MongoDB|Redis|Elasticsearch|Exchange Server|SharePoint Server|Veeam|Grafana|Zabbix|Git version|^Git$|Azure DevOps Server|Visual Studio (Professional|Enterprise|Community|Build Tools)|Citrix Virtual|VMware vCenter|Docker|FortiClient'
)

$ErrorActionPreference = 'Stop'
$rows  = [System.Collections.Generic.List[object]]::new()
$fails = [System.Collections.Generic.List[object]]::new()

function Add-Row($Computer, $Product, $Version, $Publisher, $Cycle, $Source) {
    $rows.Add([pscustomobject][ordered]@{ Computer = $Computer; Product = $Product; Version = $Version; Publisher = $Publisher; Cycle = $Cycle; Source = $Source })
}

# ---------- target list ----------
$targets = @()
if ($FromAD) {
    Import-Module ActiveDirectory
    $cutoff = (Get-Date).AddDays(-$ActiveWithinDays)
    $p = @{ Filter = "Enabled -eq 'True' -and OperatingSystem -like '*Windows*'"; Properties = 'OperatingSystem', 'OperatingSystemVersion', 'LastLogonDate' }
    if ($SearchBase) { $p.SearchBase = $SearchBase }
    $ad = Get-ADComputer @p | Where-Object { $_.LastLogonDate -ge $cutoff }
    foreach ($c in $ad) {
        $isServer = $c.OperatingSystem -match 'Server'
        if (-not $isServer -and -not $IncludeClients) { continue }
        # OS row from AD, e.g. "Windows 11 Enterprise" + "10.0 (22631)". Replaced by the live value if the server is reachable.
        Add-Row $c.Name $c.OperatingSystem $c.OperatingSystemVersion 'Microsoft' '' 'AD'
        if ($isServer) { $targets += $c.DNSHostName }
    }
    Write-Host "AD: $(@($ad).Count) active computers, scanning $($targets.Count) servers for components..."
} else {
    $targets = $ComputerName
}

# ---------- remote collector ----------
$collector = {
    param($Pattern)
    # Best-effort collection: missing registry keys/folders are normal, so don't send that noise back as errors
    $ErrorActionPreference = 'SilentlyContinue'
    $out = [System.Collections.Generic.List[object]]::new()
    function Add-Result($p, $v, $pub, $cyc) { $out.Add([pscustomobject]@{ Product = $p; Version = $v; Publisher = $pub; Cycle = $cyc }) }

    # OS
    $os = Get-CimInstance Win32_OperatingSystem
    $cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction SilentlyContinue
    $fv = if ($cv.DisplayVersion) { $cv.DisplayVersion } elseif ($cv.ReleaseId) { $cv.ReleaseId } else { '' }
    Add-Result ($os.Caption -replace '^Microsoft\s+', '').Trim() "$fv $($os.Version)".Trim() 'Microsoft' ''

    # .NET Framework 4.x (release key -> version) and 3.5
    $rel = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -ErrorAction SilentlyContinue).Release
    if ($rel) {
        $fx = switch ($rel) { { $_ -ge 533320 } { '4.8.1'; break } { $_ -ge 528040 } { '4.8'; break } { $_ -ge 461808 } { '4.7.2'; break }
                              { $_ -ge 461308 } { '4.7.1'; break } { $_ -ge 460798 } { '4.7'; break } { $_ -ge 394802 } { '4.6.2'; break }
                              { $_ -ge 394254 } { '4.6.1'; break } { $_ -ge 393295 } { '4.6'; break } default { '4.5.2' } }
        Add-Result "Microsoft .NET Framework $fx" $fx 'Microsoft' $fx
    }
    $fx35 = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v3.5' -ErrorAction SilentlyContinue
    if ($fx35.Install -eq 1) { Add-Result 'Microsoft .NET Framework 3.5 SP1' '3.5-sp1' 'Microsoft' '3.5-sp1' }

    # .NET (Core) runtimes - each version folder is an installed runtime
    $roots = @("$env:ProgramFiles\dotnet\shared", "${env:ProgramFiles(x86)}\dotnet\shared")
    $names = @{ 'Microsoft.NETCore.App' = 'Microsoft .NET Runtime'; 'Microsoft.AspNetCore.App' = 'Microsoft ASP.NET Core Runtime'; 'Microsoft.WindowsDesktop.App' = 'Microsoft Windows Desktop Runtime' }
    foreach ($root in $roots) {
        foreach ($fw in $names.Keys) {
            $dir = Join-Path $root $fw
            if (-not (Test-Path $dir)) { continue }
            foreach ($v in (Get-ChildItem $dir -Directory).Name) {
                $parts = $v -split '[.-]'
                $cyc = if ([int]$parts[0] -ge 5) { $parts[0] } else { "$($parts[0]).$($parts[1])" }
                Add-Result "$($names[$fw]) $v" $v 'Microsoft' $cyc
            }
        }
    }

    # PowerShell 7
    $pwsh = "$env:ProgramFiles\PowerShell\7\pwsh.exe"
    if (Test-Path $pwsh) { $pv = (Get-Item $pwsh).VersionInfo.ProductVersion -replace '\s.*$', ''; Add-Result "PowerShell 7 $pv" $pv 'Microsoft' '' }

    # SQL Server instances
    $inst = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL' -ErrorAction SilentlyContinue
    if ($inst) {
        $years = @{ '17' = '2025'; '16' = '2022'; '15' = '2019'; '14' = '2017'; '13' = '2016'; '12' = '2014'; '11' = '2012'; '10' = '2008' }
        foreach ($p in $inst.PSObject.Properties | Where-Object { $_.Name -notlike 'PS*' }) {
            $setup = Get-ItemProperty "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$($p.Value)\Setup" -ErrorAction SilentlyContinue
            if (-not $setup) { continue }
            $maj  = ($setup.Version -split '\.')[0]
            $yr   = $years[$maj]; if ($setup.Version -like '10.5*') { $yr = '2008 R2' }
            Add-Result "Microsoft SQL Server $yr $($setup.Edition) ($($p.Name))" $setup.Version 'Microsoft' ''
        }
    }

    # Exchange Server: 15.1 = 2016, 15.2 = 2019, 15.2 build 2562+ = Subscription Edition
    $ex = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\ExchangeServer\v15\Setup' -ErrorAction SilentlyContinue
    if ($ex -and $ex.MsiProductMajor) {
        $exv = "$($ex.MsiProductMajor).$($ex.MsiProductMinor).$($ex.MsiBuildMajor).$($ex.MsiBuildMinor)"
        $exc = if ($ex.MsiProductMinor -eq 1) { '2016' } elseif ($ex.MsiProductMinor -eq 2 -and $ex.MsiBuildMajor -ge 2562) { 'subscription' } elseif ($ex.MsiProductMinor -eq 2) { '2019' } else { '' }
        $exn = @{ '2016' = 'Exchange Server 2016'; '2019' = 'Exchange Server 2019'; 'subscription' = 'Exchange Server Subscription Edition' }[$exc]
        if ($exn) { Add-Result "Microsoft $exn" $exv 'Microsoft' $exc }
    }

    # Lifecycle-relevant installed programs (64 + 32 bit uninstall keys)
    $keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    Get-ItemProperty $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -and $_.DisplayName -match $Pattern -and -not $_.SystemComponent -and $_.DisplayName -notmatch 'Update|Hotfix|Language Pack|Exchange Server' } |
        Sort-Object DisplayName -Unique |
        ForEach-Object { Add-Result $_.DisplayName $_.DisplayVersion $_.Publisher '' }

    $out
}

if ($targets) {
    $icm = @{ ComputerName = $targets; ScriptBlock = $collector; ArgumentList = $InterestingSoftware; ThrottleLimit = $ThrottleLimit; ErrorAction = 'SilentlyContinue'; ErrorVariable = 'remoteErrors' }
    if ($Credential) { $icm.Credential = $Credential }
    $results = Invoke-Command @icm
    $reached = @{}
    foreach ($r in $results) {
        $name = ($r.PSComputerName -split '\.')[0]
        $reached[$name.ToUpper()] = $true
        Add-Row $name $r.Product $r.Version $r.Publisher $r.Cycle 'WinRM'
    }
    # Work out per-server status: reached (with row count) or unreachable (with the connection error).
    # Errors raised *inside* the collector on a reachable server are not connection failures.
    $connErr = @{}; $remoteWarn = @{}
    foreach ($e in $remoteErrors) {
        $who = if ($e.OriginInfo -and $e.OriginInfo.PSComputerName) { $e.OriginInfo.PSComputerName } elseif ($e.TargetObject) { [string]$e.TargetObject } else { '?' }
        $key = ($who -split '\.')[0].ToUpper()
        $isConn = $e.Exception -is [System.Management.Automation.Remoting.PSRemotingTransportException] -or
                  $e.FullyQualifiedErrorId -match 'PSSessionStateBroken|CannotConnect|ComputerNotFound|AccessDenied|WinRM' -or -not $e.OriginInfo
        if ($isConn) { $connErr[$key] = ($e.Exception.Message -split "`n")[0] } else { $remoteWarn[$key] = 1 + [int]$remoteWarn[$key] }
    }
    $status = foreach ($t in $targets) {
        $key = ($t -split '\.')[0].ToUpper()
        $n = @($results | Where-Object { ($_.PSComputerName -split '\.')[0].ToUpper() -eq $key }).Count
        $st = if ($n -gt 0) { 'Reached' } elseif ($connErr.ContainsKey($key)) { 'Unreachable' } else { 'No data returned' }
        if ($st -ne 'Reached') { $fails.Add([pscustomobject]@{ Computer = $key; Error = $(if ($connErr[$key]) { $connErr[$key] } else { $st }) }) }
        [pscustomobject]@{ Computer = $key; Status = $st; RowsReturned = $n; RemoteErrors = [int]$remoteWarn[$key]; Error = $connErr[$key] }
    }
    $statusFile = [IO.Path]::ChangeExtension($OutFile, '.scan-status.csv')
    $status | Sort-Object Status, Computer | Export-Csv -NoTypeInformation -Encoding UTF8 $statusFile
    $sum = $status | Group-Object Status | ForEach-Object { "$($_.Name): $($_.Count)" }
    Write-Host "WinRM scan of $(@($targets).Count) servers -> $($sum -join ' | ')  (details: $statusFile)"

    # Drop the AD-derived OS row for servers we actually reached (the live OS row is more precise)
    $keep = $rows | Where-Object { -not ($_.Source -eq 'AD' -and $reached.ContainsKey(([string]$_.Computer).ToUpper())) }
    $rows = [System.Collections.Generic.List[object]]::new(); $keep | ForEach-Object { $rows.Add($_) }
}

# ---------- Linux over SSH ----------
if ($LinuxHostFile) { $LinuxHosts += Get-Content $LinuxHostFile | Where-Object { $_ -and $_ -notmatch '^\s*#' } | ForEach-Object Trim }
if ($LinuxHosts) {
    if (-not (Get-Command ssh -ErrorAction SilentlyContinue)) { throw 'ssh.exe not found - install the Windows OpenSSH client.' }
    foreach ($h in $LinuxHosts) {
        $target = if ($SshUser) { "$SshUser@$h" } else { $h }
        # Windows PowerShell 5.1 turns ssh's stderr into a terminating error under ErrorActionPreference=Stop,
        # so run ssh with 'Continue' and treat any failure as "host not set up / unreachable" - never stop the run.
        $eap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { $raw = & ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new $target 'cat /etc/os-release; echo "KERNEL=$(uname -r)"' 2>&1; $code = $LASTEXITCODE }
        catch { $raw = $_.Exception.Message; $code = 255 }
        finally { $ErrorActionPreference = $eap }
        $raw = @($raw | ForEach-Object { "$_" })
        if ($code -ne 0) { $fails.Add([pscustomobject]@{ Computer = $h; Error = "SSH: " + (($raw | Out-String).Trim()) }); continue }
        $kv = @{}
        foreach ($line in $raw) { if ($line -match '^([A-Z_]+)="?([^"]*)"?$') { $kv[$Matches[1]] = $Matches[2] } }
        # Ubuntu 22.04.4 LTS -> cycle 22.04; RHEL/Rocky/Alma/Debian 9.4 -> cycle 9
        $cyc = switch ($kv['ID']) { 'ubuntu' { $kv['VERSION_ID'] } default { ($kv['VERSION_ID'] -split '\.')[0] } }
        $name = switch ($kv['ID']) { 'rhel' { "Red Hat Enterprise Linux $($kv['VERSION_ID'])" } default { $kv['PRETTY_NAME'] } }
        Add-Row $(if ($h -match '^\d+(\.\d+){3}$') { $h } else { ($h -split '\.')[0] }) $name $kv['VERSION_ID'] $kv['ID'] $cyc 'SSH'
    }
}

# ---------- Kubernetes / AKS via kubectl ----------
if ($KubeContexts) {
    if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) { throw 'kubectl not found.' }
    if ($KubeContexts -contains 'all') { $KubeContexts = @(kubectl config get-contexts -o name) }
    foreach ($ctx in $KubeContexts) {
        try {
            $ver = (kubectl --context $ctx version -o json 2>$null | ConvertFrom-Json).serverVersion
            if (-not $ver) { throw "no server version returned" }
            $provider = kubectl --context $ctx get nodes -o 'jsonpath={.items[0].spec.providerID}' 2>$null
            $minor = $ver.minor -replace '\D', ''
            $cyc = "$($ver.major).$minor"
            $prod = if ($provider -like 'azure://*') { 'Azure Kubernetes Service' } else { 'Kubernetes' }
            Add-Row $ctx "$prod ($ctx)" ($ver.gitVersion -replace '^v', '') 'CNCF' $cyc 'kubectl'
            # Node OS / kubelet versions can lag the control plane - record distinct kubelet minors too
            $kubelets = kubectl --context $ctx get nodes -o 'jsonpath={range .items[*]}{.status.nodeInfo.kubeletVersion}{"\n"}{end}' 2>$null |
                        Where-Object { $_ } | ForEach-Object { ($_ -replace '^v', '' -split '\.')[0..1] -join '.' } | Sort-Object -Unique
            foreach ($k in $kubelets | Where-Object { $_ -ne $cyc }) { Add-Row $ctx "$prod node pool ($ctx)" $k 'CNCF' $k 'kubectl' }
        } catch { $fails.Add([pscustomobject]@{ Computer = "k8s:$ctx"; Error = $_.Exception.Message }) }
    }
}

$rows | Export-Csv -NoTypeInformation -Encoding UTF8 $OutFile
if ($fails.Count) {
    $failFile = [IO.Path]::ChangeExtension($OutFile, '.unreachable.csv')
    $fails | Export-Csv -NoTypeInformation -Encoding UTF8 $failFile
    Write-Warning "$($fails.Count) targets not scanned (Windows servers fall back to their AD OS details). See $failFile"
}
Write-Host "Wrote $($rows.Count) rows to $OutFile"

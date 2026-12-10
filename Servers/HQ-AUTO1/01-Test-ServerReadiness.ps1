<#
.SYNOPSIS
    READ-ONLY check of a server before it is turned into the automation server (HQ-AUTO1).

.DESCRIPTION
    Makes no changes. Reports OS, domain membership, disks, installed roles/features, local
    administrators, shares, third-party software, non-Windows services, custom scheduled tasks,
    listening ports, network config, outbound connectivity (Azure DevOps / Azure / downloads),
    reachability of the domain controllers, and whether the new name is already taken.
    Ends with a list of items to review. Output is shown on screen and saved to a text file.

.EXAMPLE
    .\01-Test-ServerReadiness.ps1
    Run on HQ-AP1 in an elevated PowerShell window.

.NOTES
    Step 1 of the HQ-AUTO1 build. See README.md in this folder.
#>
[CmdletBinding()]
param(
    [string]$NewName = 'HQ-AUTO1',
    # CABI standard agents / hardware vendors - present on every server, not flagged
    [string]$ApprovedSoftware = 'Dell|Intel|Broadcom|Marvell|Mellanox|Veeam|Trend Micro|TrendAI|Heimdal|Fortinet|FortiClient|Freshdesk|Freshservice|PDQ|Xensam|Xearch|Cayosoft|Compatibility Fix Database',
    # Software that should not be on a Tier 0 server
    [string]$FlagSoftware = 'Chrome|Firefox|SupportAssist|OpenManage|Zoom|Teams|TeamViewer|AnyDesk',
    [string]$OutFile = (Join-Path $env:PUBLIC "Desktop\ServerReadiness_$($env:COMPUTERNAME)_$(Get-Date -Format yyyyMMdd-HHmm).txt")
)

$sb     = New-Object System.Text.StringBuilder
$Review = New-Object System.Collections.Generic.List[string]
function Section([string]$t) { [void]$sb.AppendLine(''); [void]$sb.AppendLine("==== $t ===="); Write-Host "Checking: $t" -ForegroundColor Cyan }
function Out-Section($o)     { [void]$sb.AppendLine((($o | Out-String -Width 200).TrimEnd())) }
function Test-Port([string]$HostName, [int]$Port, [int]$TimeoutMs = 3000) {
    $c = New-Object Net.Sockets.TcpClient
    try { $iar = $c.BeginConnect($HostName, $Port, $null, $null)
          if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { $c.EndConnect($iar); $true } else { $false } }
    catch { $false } finally { $c.Close() }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { Write-Warning 'Not elevated - some sections (features, services) may be incomplete. Re-run as Administrator for a full check.' }

# ---------------------------------------------------------------- System
Section 'System'
$os = Get-CimInstance Win32_OperatingSystem
$cs = Get-CimInstance Win32_ComputerSystem
$bios = Get-CimInstance Win32_BIOS
Out-Section ([pscustomobject]@{
    Computer     = $env:COMPUTERNAME
    OS           = $os.Caption
    Build        = $os.BuildNumber
    Domain       = $cs.Domain
    PartOfDomain = $cs.PartOfDomain
    Hardware     = "$($cs.Manufacturer) $($cs.Model)"
    SerialNumber = $bios.SerialNumber
    CPUs         = $cs.NumberOfLogicalProcessors
    RAM_GB       = [math]::Round($cs.TotalPhysicalMemory / 1GB, 1)
    LastBoot     = $os.LastBootUpTime
} | Format-List)
if (-not $cs.PartOfDomain)            { $Review.Add('Server is NOT domain-joined - join the domain before continuing.') }
if ([int]$os.BuildNumber -lt 20348)   { $Review.Add("OS is older than Windows Server 2022 (build $($os.BuildNumber)).") }
if ($cs.TotalPhysicalMemory -lt 8GB)  { $Review.Add('Less than 8 GB RAM - module installs and pipelines will be slow.') }

# ---------------------------------------------------------------- Disks / BitLocker
Section 'Disks'
$disks = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | ForEach-Object {
    [pscustomobject]@{ Drive = $_.DeviceID; SizeGB = [math]::Round($_.Size / 1GB); FreeGB = [math]::Round($_.FreeSpace / 1GB) }
}
Out-Section ($disks | Format-Table -AutoSize)
$c = $disks | Where-Object Drive -eq 'C:'
if ($c -and $c.FreeGB -lt 40) { $Review.Add("Only $($c.FreeGB) GB free on C: - need ~40 GB for tools and PowerShell modules.") }
try {
    $bl = Get-BitLockerVolume -MountPoint 'C:' -ErrorAction Stop
    Out-Section "BitLocker on C: $($bl.ProtectionStatus) ($($bl.VolumeStatus))"
    if ("$($bl.ProtectionStatus)" -ne 'On') { $Review.Add('BitLocker is off on C: - recommended for a physical server holding admin rights.') }
} catch { Out-Section 'BitLocker: not available / not installed'; $Review.Add('BitLocker feature not installed - recommended for a physical Tier 0 server.') }

# ---------------------------------------------------------------- Roles & features
Section 'Installed roles and features'
try {
    $feat = Get-WindowsFeature -ErrorAction Stop | Where-Object Installed
    Out-Section ($feat | Select-Object Name, DisplayName, FeatureType | Format-Table -AutoSize)
    $defaultRoles = 'FileAndStorage-Services','Storage-Services','File-Services','FS-FileServer'
    $extraRoles = @($feat | Where-Object { $_.FeatureType -eq 'Role' -and $_.Name -notin $defaultRoles })
    foreach ($r in $extraRoles) { $Review.Add("Role installed: $($r.DisplayName) ($($r.Name)) - remove unless needed.") }
    if ($feat | Where-Object Name -eq 'FS-SMB1') { $Review.Add('SMB1 is installed - the build script will remove it.') }
} catch { Out-Section "Could not list features: $($_.Exception.Message)" }

# ---------------------------------------------------------------- Local admins
Section 'Local Administrators group'
try {
    $admins = @(Get-LocalGroupMember -Group 'Administrators' -ErrorAction Stop)
    Out-Section ($admins | Select-Object Name, ObjectClass, PrincipalSource | Format-Table -AutoSize)
    $expected = '\\Administrator$|\\Domain Admins$'
    foreach ($a in $admins | Where-Object { $_.Name -notmatch $expected }) { $Review.Add("Extra local administrator: $($a.Name) - remove unless required.") }
} catch { Out-Section "Could not read local Administrators: $($_.Exception.Message)" }

# ---------------------------------------------------------------- Shares
Section 'File shares (non-default)'
$shares = @(Get-SmbShare -ErrorAction SilentlyContinue | Where-Object { $_.Name -notmatch '^(ADMIN|IPC|[A-Z])\$$' -and $_.Name -ne 'print$' })
if ($shares.Count) {
    Out-Section ($shares | Select-Object Name, Path, Description | Format-Table -AutoSize)
    foreach ($s in $shares) { $Review.Add("Share '$($s.Name)' -> $($s.Path) - remove; this server should not host shares.") }
} else { Out-Section 'None' }

# ---------------------------------------------------------------- Software
Section 'Installed software (non-Microsoft)'
$keys = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
$sw = @(Get-ItemProperty $keys -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -and $_.SystemComponent -ne 1 -and $_.Publisher -notmatch 'Microsoft' } |
        Select-Object DisplayName, DisplayVersion, Publisher -Unique | Sort-Object DisplayName)
if ($sw.Count) { Out-Section ($sw | Format-Table -AutoSize) } else { Out-Section 'None' }
foreach ($s in $sw) {
    if ($s.DisplayName -match $FlagSoftware) {
        $Review.Add("Software: $($s.DisplayName) $($s.DisplayVersion) - not wanted on a Tier 0 server, remove.")
    } elseif ("$($s.Publisher) $($s.DisplayName)" -notmatch $ApprovedSoftware) {
        $Review.Add("Software: $($s.DisplayName) $($s.DisplayVersion) ($($s.Publisher)) - confirm it is needed.")
    }
}

# ---------------------------------------------------------------- Services
Section 'Non-Windows services (not disabled)'
$svc = @(Get-CimInstance Win32_Service | Where-Object { $_.StartMode -ne 'Disabled' -and $_.PathName -and $_.PathName -notmatch '\\Windows\\' } |
         Select-Object Name, DisplayName, State, StartMode, StartName)
if ($svc.Count) { Out-Section ($svc | Format-Table -AutoSize) } else { Out-Section 'None' }
foreach ($s in $svc | Where-Object { $_.StartName -and $_.StartName -notmatch '^(LocalSystem|NT AUTHORITY\\|NT SERVICE\\)' }) {
    $Review.Add("Service '$($s.DisplayName)' runs as $($s.StartName) - a stored account password on this server.")
}

# ---------------------------------------------------------------- Scheduled tasks
Section 'Scheduled tasks (outside \Microsoft\)'
$tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.TaskPath -notlike '\Microsoft\*' })
if ($tasks.Count) {
    Out-Section ($tasks | Select-Object TaskPath, TaskName, State, @{n='RunAs';e={$_.Principal.UserId}}, @{n='Action';e={($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join '; '}} | Format-Table -AutoSize -Wrap)
    foreach ($t in $tasks) { $Review.Add("Scheduled task: $($t.TaskPath)$($t.TaskName) - remove unless needed.") }
} else { Out-Section 'None' }

# ---------------------------------------------------------------- Listening ports
Section 'Listening TCP ports'
$listen = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
          Select-Object LocalPort, @{n='Process';e={ (Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue).ProcessName }} -Unique |
          Sort-Object LocalPort
Out-Section ($listen | Format-Table -AutoSize)
$knownPorts   = 135,139,445,3389,5985,5986,47001,7680          # RPC, NetBIOS, SMB, RDP, WinRM, Delivery Optimisation
$knownProcs   = 'lsass|wininit|services|spoolsv|svchost|Veeam|Heimdal|EndpointBasecamp|dsm_ism'   # RPC dynamic ports / approved agents
foreach ($p in $listen | Where-Object { $_.LocalPort -notin $knownPorts -and $_.LocalPort -lt 49152 }) {
    if ($p.Process -eq 'System') {
        $Review.Add("Listening on TCP $($p.LocalPort) via HTTP.sys (System) - identify with: netsh http show servicestate view=requestq")
    } elseif ($p.LocalPort -eq 1311) {
        $Review.Add('Listening on TCP 1311 - Dell OpenManage Server Administrator web UI. Remove OMSA (iDRAC covers it) or block the port.')
    } elseif ($p.Process -notmatch $knownProcs) {
        $Review.Add("Listening on TCP $($p.LocalPort) ($($p.Process)) - check what this is.")
    }
}

# ---------------------------------------------------------------- Network
Section 'Network configuration'
$ipcfg = Get-NetIPConfiguration | Where-Object { $_.IPv4Address -and ($_.IPv4Address.IPAddress -notlike '169.254.*') -and $_.NetAdapter.Status -eq 'Up' }
$apipa = @(Get-NetIPConfiguration | Where-Object { $_.IPv4Address.IPAddress -like '169.254.*' -and $_.InterfaceAlias -ne 'Ethernet' })   # 'Ethernet' 169.254.0.x = iDRAC Service Module USB NIC
if ($apipa.Count) { $Review.Add("$($apipa.Count) unused adapter(s) with no address ($(($apipa.InterfaceAlias) -join ', ')) - disable them.") }
Out-Section ($ipcfg | ForEach-Object {
    [pscustomobject]@{
        Interface = $_.InterfaceAlias
        IPv4      = ($_.IPv4Address.IPAddress -join ', ')
        Gateway   = ($_.IPv4DefaultGateway.NextHop -join ', ')
        DNS       = ($_.DNSServer | Where-Object AddressFamily -eq 2 | ForEach-Object { $_.ServerAddresses }) -join ', '
        DHCP      = (Get-NetIPInterface -InterfaceIndex $_.InterfaceIndex -AddressFamily IPv4).Dhcp
    } } | Format-Table -AutoSize)
foreach ($i in $ipcfg) {
    if ((Get-NetIPInterface -InterfaceIndex $i.InterfaceIndex -AddressFamily IPv4).Dhcp -eq 'Enabled') { $Review.Add("Interface '$($i.InterfaceAlias)' uses DHCP - give the server a static IP / reservation.") }
}

# ---------------------------------------------------------------- Outbound connectivity
Section 'Outbound HTTPS (needed by the Azure DevOps agent and tools)'
$endpoints = 'dev.azure.com','download.agent.dev.azure.com','login.microsoftonline.com','management.azure.com',
             'graph.microsoft.com','aka.ms','www.powershellgallery.com','api.github.com','github.com',
             'objects.githubusercontent.com','dl.k8s.io','azcliprod.blob.core.windows.net'
$net = foreach ($e in $endpoints) { [pscustomobject]@{ Endpoint = $e; Port = 443; Reachable = (Test-Port $e 443) } }
Out-Section ($net | Format-Table -AutoSize)
foreach ($n in $net | Where-Object { -not $_.Reachable }) { $Review.Add("Cannot reach $($n.Endpoint):443 - ask for a firewall/proxy rule.") }

# ---------------------------------------------------------------- DCs
Section 'Domain controller reachability'
try {
    $dom = [System.DirectoryServices.ActiveDirectory.Domain]::GetCurrentDomain()
    $dcRes = foreach ($dc in $dom.DomainControllers) {
        [pscustomobject]@{ DC = $dc.Name; Site = $dc.SiteName; LDAP = (Test-Port $dc.Name 389); WinRM = (Test-Port $dc.Name 5985); SMB = (Test-Port $dc.Name 445) }
    }
    Out-Section ($dcRes | Format-Table -AutoSize)
    foreach ($d in $dcRes | Where-Object { -not ($_.LDAP -and $_.WinRM -and $_.SMB) }) { $Review.Add("DC $($d.DC): LDAP=$($d.LDAP) WinRM=$($d.WinRM) SMB=$($d.SMB) - AD health checks need all three.") }
} catch { Out-Section "Could not enumerate DCs: $($_.Exception.Message)" }

# ---------------------------------------------------------------- New name
Section "Is the name $NewName free?"
$inAd = $null
try { $inAd = ([adsisearcher]"(&(objectCategory=computer)(cn=$NewName))").FindOne() } catch {}
$inDns = $null
try { $inDns = Resolve-DnsName -Name $NewName -Type A -ErrorAction Stop } catch {}
Out-Section ([pscustomobject]@{ ExistsInAD = [bool]$inAd; ExistsInDNS = [bool]$inDns } | Format-List)
if ($inAd)  { $Review.Add("A computer object named $NewName already exists in AD ($($inAd.Path)) - delete it or choose another name.") }
if ($inDns) { $Review.Add("DNS already has an A record for $NewName ($($inDns.IPAddress -join ', ')) - remove the stale record.") }

# ---------------------------------------------------------------- Updates / reboot
Section 'Updates and pending reboot'
$hf = Get-HotFix -ErrorAction SilentlyContinue | Where-Object InstalledOn | Sort-Object InstalledOn -Descending | Select-Object -First 1
$pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
           (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
Out-Section ([pscustomobject]@{ LastUpdate = $(if ($hf) { "$($hf.HotFixID) on $($hf.InstalledOn.ToString('yyyy-MM-dd'))" } else { 'unknown' }); RebootPending = $pending } | Format-List)
if ($hf -and ((Get-Date) - $hf.InstalledOn).TotalDays -gt 35) { $Review.Add("Last update was $($hf.InstalledOn.ToString('yyyy-MM-dd')) - fully patch the server before building.") }
if ($pending) { $Review.Add('A reboot is pending - reboot before continuing.') }

# ---------------------------------------------------------------- Summary
Section 'ITEMS TO REVIEW'
if ($Review.Count) { $i = 0; foreach ($r in $Review) { $i++; [void]$sb.AppendLine(("{0,2}. {1}" -f $i, $r)) } }
else { [void]$sb.AppendLine('Nothing found - ready for step 2 (rename).') }

$sb.ToString() | Out-File -FilePath $OutFile -Encoding UTF8
Write-Host ''
Write-Host '==== ITEMS TO REVIEW ====' -ForegroundColor Yellow
if ($Review.Count) { $Review | ForEach-Object { Write-Host " - $_" -ForegroundColor Yellow } } else { Write-Host ' Nothing found - ready for step 2.' -ForegroundColor Green }
Write-Host "`nFull report saved to: $OutFile" -ForegroundColor Green

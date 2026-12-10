<#
.SYNOPSIS
    Read-only collection of Active Directory topology, replication and core
    configuration for a design review. Makes NO changes.

.USAGE
    Run on a domain controller (or a management box with RSAT AD + DNS tools)
    as a Domain Admin / Enterprise Admin read account, in an elevated PowerShell:

        .\Get-ADDesignReview.ps1
        .\Get-ADDesignReview.ps1 -OutputRoot D:\Temp

    Produces a folder and a .zip under OutputRoot. Review it, then attach the zip.
    Output contains hostnames, IPs and subnets, but no passwords or hashes.
#>
[CmdletBinding()]
param(
    [string]$OutputRoot = "$env:USERPROFILE\Desktop",
    [int]$NetlogonTailLines = 2000
)

$ErrorActionPreference = 'Continue'
Import-Module ActiveDirectory -ErrorAction Stop
$haveDns = [bool](Get-Module -ListAvailable DnsServer)
if ($haveDns) { Import-Module DnsServer }

$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$out   = Join-Path $OutputRoot "AD-Review-$stamp"
New-Item -ItemType Directory -Path $out -Force | Out-Null
$log   = Join-Path $out '_errors.txt'

function Save {
    param([string]$Name, [scriptblock]$Block, [switch]$Text)
    Write-Host "Collecting $Name..." -ForegroundColor Cyan
    try {
        $data = & $Block
        if ($Text) { $data | Out-File (Join-Path $out "$Name.txt") -Encoding utf8 -Width 400 }
        else       { $data | Export-Csv (Join-Path $out "$Name.csv") -NoTypeInformation -Encoding utf8 }
    } catch {
        "[$Name] $($_.Exception.Message)" | Out-File $log -Append -Encoding utf8
    }
}

$forest = Get-ADForest
$domain = Get-ADDomain
$rootDSE = Get-ADRootDSE
$configNC = $rootDSE.configurationNamingContext

# ---------- Forest / domain ----------
Save '01-forest' { $forest | Select-Object Name, ForestMode, RootDomain, Domains,
    @{n='Sites';e={$_.Sites -join '; '}}, @{n='GlobalCatalogs';e={$_.GlobalCatalogs -join '; '}},
    SchemaMaster, DomainNamingMaster, @{n='UPNSuffixes';e={$_.UPNSuffixes -join '; '}} }

Save '02-domains' { foreach ($d in $forest.Domains) {
    Get-ADDomain -Server $d | Select-Object DNSRoot, NetBIOSName, DomainMode,
        PDCEmulator, RIDMaster, InfrastructureMaster, ParentDomain,
        @{n='ChildDomains';e={$_.ChildDomains -join '; '}} } }

Save '03-schema-tombstone-features' {
    $schemaVer = (Get-ADObject $rootDSE.schemaNamingContext -Properties objectVersion).objectVersion
    $dsSvc = Get-ADObject "CN=Directory Service,CN=Windows NT,CN=Services,$configNC" -Properties tombstoneLifetime, msDS-DeletedObjectLifetime
    $rb = Get-ADOptionalFeature -Filter "Name -eq 'Recycle Bin Feature'"
    $pam = Get-ADOptionalFeature -Filter "Name -eq 'Privileged Access Management Feature'" -ErrorAction SilentlyContinue
    $krb = Get-ADUser krbtgt -Properties PasswordLastSet
    [pscustomobject]@{
        SchemaObjectVersion   = $schemaVer
        TombstoneLifetime     = $dsSvc.tombstoneLifetime
        DeletedObjectLifetime = $dsSvc.'msDS-DeletedObjectLifetime'
        RecycleBinEnabled     = [bool]$rb.EnabledScopes
        PAMEnabled            = [bool]$pam.EnabledScopes
        KrbtgtPasswordLastSet = $krb.PasswordLastSet
    } }

# ---------- Domain controllers ----------
$dcs = foreach ($d in $forest.Domains) { Get-ADDomainController -Filter * -Server $d }
Save '04-domain-controllers' { $dcs | Select-Object Name, Domain, Site, IPv4Address, IPv6Address,
    OperatingSystem, OperatingSystemVersion, IsGlobalCatalog, IsReadOnly,
    @{n='Roles';e={$_.OperationMasterRoles -join '; '}}, Enabled }

# ---------- Sites, subnets, links ----------
Save '05-sites' { Get-ADReplicationSite -Filter * -Properties * | Select-Object Name, Description,
    InterSiteTopologyGenerator, AutomaticInterSiteTopologyGenerationEnabled,
    AutomaticTopologyGenerationEnabled, RedundantServerTopologyEnabled,
    UniversalGroupCachingEnabled, UniversalGroupCachingRefreshSite,
    ScheduleHashingEnabled, WindowsServer2003KCCBehaviorEnabled,
    WindowsServer2003KCCIgnoreScheduleEnabled, WindowsServer2003KCCSiteLinkBridgingEnabled,
    @{n='Options';e={$_.options}} }

Save '06-subnets' { Get-ADReplicationSubnet -Filter * -Properties * |
    Select-Object Name, @{n='Site';e={($_.Site -split ',')[0] -replace 'CN='}}, Location, Description }

Save '07-site-links' { Get-ADReplicationSiteLink -Filter * -Properties * | Select-Object Name, Cost,
    ReplicationFrequencyInMinutes, InterSiteTransportProtocol,
    @{n='Sites';e={($_.SitesIncluded | ForEach-Object { ($_ -split ',')[0] -replace 'CN=' }) -join '; '}},
    @{n='Options';e={$_.options}},
    @{n='ChangeNotification';e={ if ($_.options -band 1) {'Enabled'} else {'Disabled'} }},
    @{n='HasSchedule';e={ [bool]$_.ReplicationSchedule }}, Description }

Save '08-site-link-bridges' { Get-ADReplicationSiteLinkBridge -Filter * -Properties * |
    Select-Object Name, @{n='SiteLinks';e={$_.SiteLinksIncluded -join '; '}} }

Save '09-ip-transport' {
    $ip = Get-ADObject "CN=IP,CN=Inter-Site Transports,CN=Sites,$configNC" -Properties options
    [pscustomobject]@{
        Options = $ip.options
        BridgeAllSiteLinks = if ($ip.options -band 2) { 'Disabled (manual bridges)' } else { 'Enabled (default)' }
    } }

Save '10-preferred-bridgeheads' {
    Get-ADObject -SearchBase "CN=Sites,$configNC" -LDAPFilter '(objectClass=server)' -Properties bridgeheadTransportList, dNSHostName |
        Where-Object { $_.bridgeheadTransportList } |
        Select-Object Name, dNSHostName, @{n='Transports';e={$_.bridgeheadTransportList -join '; '}} }

Save '11-connection-objects' { foreach ($dc in $dcs) {
    Get-ADReplicationConnection -Filter * -Server $dc.HostName -Properties * -ErrorAction SilentlyContinue |
        Select-Object @{n='TargetDC';e={$dc.Name}}, @{n='TargetSite';e={$dc.Site}},
            @{n='SourceServer';e={($_.ReplicateFromDirectoryServer -split ',')[1] -replace 'CN='}},
            AutoGenerated, Enabled, @{n='Options';e={$_.options}}, Name } }

# ---------- Replication health ----------
Save '12-repl-partner-metadata' { foreach ($dc in $dcs) {
    Get-ADReplicationPartnerMetadata -Target $dc.HostName -Scope Server -ErrorAction SilentlyContinue |
        Select-Object Server, Partner, Partition, PartnerType, IntersiteTransportType,
            LastReplicationAttempt, LastReplicationSuccess, LastReplicationResult,
            ConsecutiveReplicationFailures } }

Save '13-repl-failures' { Get-ADReplicationFailure -Target $forest.Name -Scope Forest -ErrorAction SilentlyContinue |
    Select-Object Server, Partner, FailureType, FailureCount, FirstFailureTime, LastError }

Save 'repadmin-replsummary' { repadmin /replsummary } -Text
Save 'repadmin-showrepl'    { repadmin /showrepl * /csv } -Text
Save 'repadmin-queue'       { repadmin /queue * } -Text
Save 'repadmin-bridgeheads' { repadmin /bridgeheads * /verbose } -Text
Save 'repadmin-istg'        { repadmin /istg * /verbose } -Text
Save 'repadmin-latency'     { repadmin /showutdvec * $domain.DistinguishedName /latency } -Text
Save 'dcdiag-enterprise'    { dcdiag /e /q /skip:SystemLog } -Text
Save 'dcdiag-dns'           { dcdiag /test:DNS /e /v } -Text
Save 'sysvol-dfsrmig'       { dfsrmig /getglobalstate; dfsrmig /getmigrationstate } -Text

# ---------- Time ----------
Save 'w32tm-pdc-config' { w32tm /query /computer:$($domain.PDCEmulator) /configuration } -Text
Save 'w32tm-pdc-source' { w32tm /query /computer:$($domain.PDCEmulator) /source } -Text
Save 'w32tm-monitor'    { w32tm /monitor /domain:$($domain.DNSRoot) } -Text

# ---------- DNS ----------
if ($haveDns) {
    Save '14-dns-zones' { foreach ($dc in $dcs) {
        Get-DnsServerZone -ComputerName $dc.HostName -ErrorAction SilentlyContinue | Where-Object { -not $_.IsAutoCreated } |
            Select-Object @{n='DC';e={$dc.Name}}, ZoneName, ZoneType, IsDsIntegrated, ReplicationScope,
                DynamicUpdate, IsReverseLookupZone, @{n='Aging';e={ try { (Get-DnsServerZoneAging -Name $_.ZoneName -ComputerName $dc.HostName).AgingEnabled } catch { 'n/a' } }} } }
    Save '15-dns-forwarders' { foreach ($dc in $dcs) {
        $f = Get-DnsServerForwarder -ComputerName $dc.HostName -ErrorAction SilentlyContinue
        [pscustomobject]@{ DC=$dc.Name; Forwarders=($f.IPAddress.IPAddressToString -join '; '); UseRootHint=$f.UseRootHint; Timeout=$f.Timeout } } }
    Save '16-dns-scavenging' { foreach ($dc in $dcs) {
        $s = Get-DnsServerScavenging -ComputerName $dc.HostName -ErrorAction SilentlyContinue
        [pscustomobject]@{ DC=$dc.Name; ScavengingState=$s.ScavengingState; Interval=$s.ScavengingInterval;
            NoRefresh=$s.NoRefreshInterval; Refresh=$s.RefreshInterval; LastRun=$s.LastScavengeTime } } }
    Save '17-dns-conditional-forwarders' { foreach ($dc in $dcs) {
        Get-DnsServerZone -ComputerName $dc.HostName -ErrorAction SilentlyContinue | Where-Object ZoneType -eq 'Forwarder' |
            Select-Object @{n='DC';e={$dc.Name}}, ZoneName, IsDsIntegrated, ReplicationScope, MasterServers } }
}

Save '18-dc-nic-dns-client' { foreach ($dc in $dcs) {
    try {
        Get-CimInstance Win32_NetworkAdapterConfiguration -ComputerName $dc.HostName -Filter 'IPEnabled=True' -ErrorAction Stop |
            Select-Object @{n='DC';e={$dc.Name}}, Description,
                @{n='IP';e={$_.IPAddress -join '; '}}, @{n='DNSServers';e={$_.DNSServerSearchOrder -join '; '}}
    } catch { [pscustomobject]@{ DC=$dc.Name; Description='unreachable via CIM'; IP=''; DNSServers='' } } } }

# ---------- Clients landing in no site (missing subnets) ----------
Save '19-netlogon-no-client-site' { foreach ($dc in $dcs) {
    $p = "\\$($dc.HostName)\admin`$\debug\netlogon.log"
    if (Test-Path $p) {
        Get-Content $p -Tail $NetlogonTailLines | Select-String 'NO_CLIENT_SITE' | ForEach-Object {
            if ($_ -match 'NO_CLIENT_SITE:\s+(\S+)\s+(\S+)') {
                [pscustomobject]@{ DC=$dc.Name; Client=$Matches[1]; ClientIP=$Matches[2] } } } } } }

# ---------- Lightweight hygiene counts ----------
Save '20-hygiene' {
    $cutoff = (Get-Date).AddDays(-90)
    [pscustomobject]@{
        Domain                  = $domain.DNSRoot
        ComputersTotal          = (Get-ADComputer -Filter *).Count
        ComputersStale90d       = (Get-ADComputer -Filter { LastLogonTimeStamp -lt $cutoff -and Enabled -eq $true }).Count
        UsersEnabled            = (Get-ADUser -Filter { Enabled -eq $true }).Count
        UsersStale90d           = (Get-ADUser -Filter { LastLogonTimeStamp -lt $cutoff -and Enabled -eq $true }).Count
        DomainAdminsCount       = (Get-ADGroupMember 'Domain Admins' -Recursive).Count
        EnterpriseAdminsCount   = (Get-ADGroupMember 'Enterprise Admins' -Recursive -Server $forest.RootDomain).Count
        SchemaAdminsCount       = (Get-ADGroupMember 'Schema Admins' -Recursive -Server $forest.RootDomain).Count
        FineGrainedPwdPolicies  = (Get-ADFineGrainedPasswordPolicy -Filter *).Count
        GPOCount                = (Get-ADObject -Filter { objectClass -eq 'groupPolicyContainer' } -SearchBase "CN=Policies,CN=System,$($domain.DistinguishedName)").Count
        Trusts                  = ((Get-ADTrust -Filter *).Name -join '; ')
    } }

Save '21-default-password-policy' { Get-ADDefaultDomainPasswordPolicy | Select-Object MinPasswordLength,
    PasswordHistoryCount, MaxPasswordAge, MinPasswordAge, ComplexityEnabled, LockoutThreshold,
    LockoutDuration, LockoutObservationWindow, ReversibleEncryptionEnabled }

# ---------- Package ----------
$zip = "$out.zip"
Compress-Archive -Path "$out\*" -DestinationPath $zip -Force
Write-Host "`nDone. Review then attach: $zip" -ForegroundColor Green
if (Test-Path $log) { Write-Host "Some items failed - see _errors.txt" -ForegroundColor Yellow }
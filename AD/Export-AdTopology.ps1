<#
.SYNOPSIS
  Read-only export of the Active Directory layout, for the AD diagram: forest, domains, FSMO roles, sites, subnets,
  site links, domain controllers (site, IP, OS, GC, RODC), replication partners, trusts, Entra Connect, NPS and top-level OUs.
  Changes nothing. Needs the RSAT AD PowerShell module and a normal domain user.
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File C:\scripts\AD\Export-AdTopology.ps1
  -> C:\scripts\AD\ad-topology.json
#>
param([string]$Out = (Join-Path $PSScriptRoot 'ad-topology.json'))
$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory
$forest = Get-ADForest
$domain = Get-ADDomain
$cfg    = (Get-ADRootDSE).configurationNamingContext
function Invoke-Safe($sb) { try { & $sb } catch { "ERROR: $($_.Exception.Message)" } }

$r = [ordered]@{}
$r.exported = (Get-Date).ToString('s')
$r.forest = [ordered]@{ name = $forest.Name; mode = "$($forest.ForestMode)"; domains = @($forest.Domains); schemaMaster = $forest.SchemaMaster
                        domainNamingMaster = $forest.DomainNamingMaster; globalCatalogs = @($forest.GlobalCatalogs); upnSuffixes = @($forest.UPNSuffixes) }
$r.domains = @(foreach ($d in $forest.Domains) { $x = Get-ADDomain -Server $d
    [ordered]@{ name = $x.DNSRoot; netbios = $x.NetBIOSName; mode = "$($x.DomainMode)"; pdc = $x.PDCEmulator; rid = $x.RIDMaster; infra = $x.InfrastructureMaster } })
$r.dcs = @(foreach ($d in $forest.Domains) { Get-ADDomainController -Filter * -Server $d | Sort-Object HostName | ForEach-Object {
    [ordered]@{ name = $_.HostName; domain = $_.Domain; site = $_.Site; ip = $_.IPv4Address; os = $_.OperatingSystem
                gc = $_.IsGlobalCatalog; rodc = $_.IsReadOnly; roles = @($_.OperationMasterRoles | ForEach-Object { "$_" }) } } })
$r.sites = @(Invoke-Safe { Get-ADReplicationSite -Filter * -Properties Description | Sort-Object Name | ForEach-Object { [ordered]@{ name = $_.Name; description = $_.Description } } })
$r.subnets = @(Invoke-Safe { Get-ADReplicationSubnet -Filter * -Properties Location | Sort-Object Name | ForEach-Object {
    [ordered]@{ subnet = $_.Name; site = if ($_.Site) { ($_.Site -split ',')[0] -replace '^CN=' } else { '(none)' }; location = $_.Location } } })
$r.siteLinks = @(Invoke-Safe { Get-ADReplicationSiteLink -Filter * | ForEach-Object {
    [ordered]@{ name = $_.Name; cost = $_.Cost; intervalMinutes = $_.ReplicationFrequencyInMinutes; sites = @($_.SitesIncluded | ForEach-Object { ($_ -split ',')[0] -replace '^CN=' }) } } })
$r.replication = @(foreach ($dc in $r.dcs) { Invoke-Safe { Get-ADReplicationPartnerMetadata -Target $dc.name -Scope Server -PartnerType Inbound | ForEach-Object {
    [ordered]@{ dc = $dc.name; from = (($_.Partner -split ',')[1] -replace '^CN='); lastSuccess = "$($_.LastReplicationSuccess)"; failures = $_.ConsecutiveReplicationFailures } } } })
$r.trusts = @(Invoke-Safe { Get-ADTrust -Filter * | ForEach-Object { [ordered]@{ target = $_.Target; direction = "$($_.Direction)"; type = "$($_.TrustType)"; forestTransitive = $_.ForestTransitive } } })
# Entra Connect / Cloud Sync: the sync service accounts name the server they run on
$r.entraSync = @(Invoke-Safe { Get-ADUser -LDAPFilter '(|(sAMAccountName=MSOL_*)(sAMAccountName=AAD_*)(sAMAccountName=pGMSA_*)(sAMAccountName=ADToAADSyncServiceAccount))' -Properties Description |
    ForEach-Object { [ordered]@{ account = $_.SamAccountName; description = $_.Description } } })
$r.seamlessSso = [bool](Invoke-Safe { Get-ADComputer AZUREADSSOACC -ErrorAction Stop })
# NPS servers registered in AD
$r.nps = @(Invoke-Safe { (Get-ADGroupMember 'RAS and IAS Servers' | ForEach-Object Name) })
$r.ous = @(Invoke-Safe { Get-ADOrganizationalUnit -SearchScope OneLevel -SearchBase $domain.DistinguishedName -Filter * | Sort-Object Name | ForEach-Object Name })
$r.counts = [ordered]@{ users = (Get-ADUser -Filter 'Enabled -eq $true').Count; computers = (Get-ADComputer -Filter 'Enabled -eq $true').Count
                        servers = (Get-ADComputer -Filter 'Enabled -eq $true -and OperatingSystem -like "*Server*"').Count; groups = (Get-ADGroup -Filter *).Count }
$r | ConvertTo-Json -Depth 6 | Set-Content -Path $Out -Encoding UTF8
"Written $Out  ($($r.dcs.Count) DCs, $($r.sites.Count) sites, $($r.subnets.Count) subnets)"

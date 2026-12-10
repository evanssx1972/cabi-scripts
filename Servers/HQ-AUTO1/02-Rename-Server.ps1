<#
.SYNOPSIS
    Renames this server (HQ-AP1) to HQ-AUTO1 in Windows and Active Directory, then restarts.

.DESCRIPTION
    Checks the new name is free in AD and DNS, renames the computer (the AD computer object is
    renamed with it - group memberships and GPO links are kept), and restarts when you confirm.
    Run as a domain account allowed to rename the computer object (e.g. Domain Admins).

.EXAMPLE
    .\02-Rename-Server.ps1
.EXAMPLE
    .\02-Rename-Server.ps1 -DomainCredential (Get-Credential CABI\adm-sevans)

.NOTES
    Step 2 of the HQ-AUTO1 build. See README.md in this folder.
#>
#Requires -RunAsAdministrator
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$NewName = 'HQ-AUTO1',
    [pscredential]$DomainCredential
)

if ($env:COMPUTERNAME -ieq $NewName) { Write-Host "Already named $NewName - nothing to do." -ForegroundColor Green; return }
if ($NewName.Length -gt 15) { throw "Computer names must be 15 characters or fewer ('$NewName' is $($NewName.Length))." }

# Name must be free
$inAd = $null; try { $inAd = ([adsisearcher]"(&(objectCategory=computer)(cn=$NewName))").FindOne() } catch {}
if ($inAd) { throw "AD already has a computer named $NewName ($($inAd.Path)). Remove it first." }
$inDns = $null; try { $inDns = Resolve-DnsName -Name $NewName -Type A -ErrorAction Stop } catch {}
if ($inDns) { Write-Warning "DNS has an A record for $NewName ($($inDns.IPAddress -join ', ')). Remove the stale record after the rename." }

Write-Host "Renaming $env:COMPUTERNAME -> $NewName" -ForegroundColor Cyan
$params = @{ NewName = $NewName; Force = $true; ErrorAction = 'Stop' }
if ($DomainCredential) { $params.DomainCredential = $DomainCredential }
if ($PSCmdlet.ShouldProcess($env:COMPUTERNAME, "Rename to $NewName")) {
    Rename-Computer @params
    Write-Host "Renamed. The new name takes effect after a restart." -ForegroundColor Green
    $ans = Read-Host 'Restart now? (Y/N)'
    if ($ans -match '^[Yy]') { Restart-Computer -Force }
    else { Write-Host 'Remember to restart before step 3.' -ForegroundColor Yellow }
}

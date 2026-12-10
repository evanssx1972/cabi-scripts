<#
.SYNOPSIS
    Creates the group Managed Service Account (gMSA) that the Azure DevOps agent on HQ-AUTO1 runs as.

.DESCRIPTION
    A gMSA is an AD account whose password AD generates and rotates automatically. Nobody knows
    it, so it cannot be phished or reused, and nothing breaks when it changes.

      1  Checks the KDS root key exists (required once per forest for gMSAs); creates it if missing.
      2  Creates group SG-AutomationAgents and adds HQ-AUTO1 to it. Only members of this group
         can use the gMSA (add a second agent server here later).
      3  Creates the gMSA  gMSA-ADOAgent  (AES only).
      4  OPTIONAL -GrantDomainControllerAdmin: adds the gMSA to the domain's built-in
         'Administrators' group = local admin on every DC. The AD health check needs this for its
         remote checks (services, disks, events, certificates, patching over WinRM). This makes
         HQ-AUTO1 a Tier 0 asset - see README.md. Without it, those checks report 'Check failed'.

    Changes AD. Run once from a machine with the ActiveDirectory module, as a Domain Admin.

.EXAMPLE
    .\04-New-AgentServiceAccount.ps1 -WhatIf          # show what would happen
.EXAMPLE
    .\04-New-AgentServiceAccount.ps1                  # create group + gMSA only
.EXAMPLE
    .\04-New-AgentServiceAccount.ps1 -GrantDomainControllerAdmin

.NOTES
    Step 4 of the HQ-AUTO1 build. Afterwards RESTART HQ-AUTO1 so it picks up its new group
    membership, then run step 5 on HQ-AUTO1.
#>
#Requires -Modules ActiveDirectory
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateLength(1, 15)][string]$AccountName = 'gMSA-ADOAgent',
    [string]$ServerName  = 'HQ-AUTO1',
    [string]$HostGroup   = 'SG-AutomationAgents',
    [string]$Path,                                  # OU for the group; default = Users container
    [switch]$GrantDomainControllerAdmin
)
$ErrorActionPreference = 'Stop'
$domain = Get-ADDomain
Write-Host "Domain: $($domain.DNSRoot)" -ForegroundColor Cyan

# 1. KDS root key - the KDS cmdlets only work ON a domain controller, so run them on the
#    forest root PDC over PowerShell remoting (needs Enterprise Admins / root Domain Admins).
$forest  = Get-ADForest
$rootPdc = (Get-ADDomain -Identity $forest.RootDomain).PDCEmulator
Write-Host "Checking KDS root key on $rootPdc" -ForegroundColor Cyan
$kds = @(Invoke-Command -ComputerName $rootPdc -ScriptBlock { Get-KdsRootKey } -ErrorAction Stop)
if (-not $kds.Count) {
    Write-Warning "No KDS root key exists in forest $($forest.Name). Creating one on $rootPdc."
    if ($PSCmdlet.ShouldProcess("Forest $($forest.Name) (on $rootPdc)", 'Add-KdsRootKey -EffectiveImmediately')) {
        $new = Invoke-Command -ComputerName $rootPdc -ScriptBlock { Add-KdsRootKey -EffectiveImmediately } -ErrorAction Stop
        Write-Host "KDS root key created: $new" -ForegroundColor Green
        Write-Warning ("The key becomes usable at {0:dd/MM/yyyy HH:mm} (10 hours, to replicate to every DC). Re-run this script after that." -f (Get-Date).AddHours(10))
        return
    }
} else {
    $usable = @($kds | Where-Object { $_.EffectiveTime -le (Get-Date) })
    if (-not $usable.Count) { Write-Warning "KDS root key exists but is not effective until $($kds[0].EffectiveTime). Re-run after that."; return }
    Write-Host 'KDS root key: present' -ForegroundColor Green
}

# 2. Host group
$computer = Get-ADComputer -Identity $ServerName
$grp = Get-ADGroup -Filter "Name -eq '$HostGroup'"
if (-not $grp) {
    $gp = @{ Name = $HostGroup; GroupScope = 'Global'; GroupCategory = 'Security'
             Description = "Computers allowed to use the $AccountName gMSA (Azure DevOps agents)" }
    if ($Path) { $gp.Path = $Path }
    if ($PSCmdlet.ShouldProcess($HostGroup, 'Create group')) { $grp = New-ADGroup @gp -PassThru; Write-Host "Created group $HostGroup" -ForegroundColor Green }
} else { Write-Host "Group $HostGroup exists" -ForegroundColor Green }
if ($grp -and -not (Get-ADGroupMember $grp | Where-Object { $_.SID -eq $computer.SID })) {
    if ($PSCmdlet.ShouldProcess($HostGroup, "Add $ServerName")) { Add-ADGroupMember -Identity $grp -Members $computer; Write-Host "Added $ServerName to $HostGroup" -ForegroundColor Green }
}

# 3. gMSA
$sa = Get-ADServiceAccount -Filter "Name -eq '$AccountName'"
if (-not $sa) {
    if ($PSCmdlet.ShouldProcess($AccountName, 'Create gMSA')) {
        $sa = New-ADServiceAccount -Name $AccountName -DNSHostName "$AccountName.$($domain.DNSRoot)" `
                -PrincipalsAllowedToRetrieveManagedPassword $HostGroup `
                -KerberosEncryptionType AES128, AES256 `
                -Description "Azure DevOps agent on $ServerName (it-scripts pipelines)" -PassThru
        Write-Host "Created gMSA $($domain.NetBIOSName)\$AccountName`$" -ForegroundColor Green
    }
} else { Write-Host "gMSA $AccountName exists" -ForegroundColor Green }

# 4. Optional DC admin rights
if ($GrantDomainControllerAdmin -and $sa) {
    $admins = Get-ADGroup -Identity 'S-1-5-32-544'   # BUILTIN\Administrators (domain) = local admin on DCs
    if (-not (Get-ADGroupMember $admins | Where-Object { $_.SID -eq $sa.SID })) {
        if ($PSCmdlet.ShouldProcess('BUILTIN\Administrators', "Add $AccountName")) {
            Add-ADGroupMember -Identity $admins -Members $sa
            Write-Host "Added $AccountName to the domain's built-in Administrators group (admin on DCs)." -ForegroundColor Yellow
        }
    } else { Write-Host "$AccountName already in built-in Administrators" -ForegroundColor Green }
}

Write-Host ''
Write-Host 'NEXT:' -ForegroundColor Cyan
Write-Host "  1. Restart $ServerName (so it picks up membership of $HostGroup)."
Write-Host "  2. On $ServerName run 05-Install-AdoAgent.ps1"
if (-not $GrantDomainControllerAdmin) {
    Write-Host '  Note: the gMSA has NO admin rights on DCs. Re-run with -GrantDomainControllerAdmin when you' -ForegroundColor Yellow
    Write-Host '        are ready to schedule the AD health check from the pipeline.' -ForegroundColor Yellow
}

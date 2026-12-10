<#
.SYNOPSIS
    Installs the Azure DevOps (Azure Pipelines) agent on HQ-AUTO1 as a service running under the gMSA.

.DESCRIPTION
      1  Installs and tests the gMSA on this server.
      2  Downloads the latest Windows x64 agent and unpacks it to D:\agent.
      3  Registers it with https://dev.azure.com/CABIADS in agent pool 'HQ-OnPrem', as a Windows
         service running as CABI\gMSA-ADOAgent$ (no password - AD manages it).
      4  Gives the gMSA write access to D:\ScriptOutput and checks the service is running.

    Registration needs a short-lived Personal Access Token (PAT) with scope
    'Agent Pools (Read & manage)'. You are prompted for it; it is not stored. Revoke it afterwards -
    the agent keeps working with its own credentials.

.EXAMPLE
    .\05-Install-AdoAgent.ps1
.EXAMPLE
    .\05-Install-AdoAgent.ps1 -Reconfigure           # remove and re-register the agent

.NOTES
    Step 5 of the HQ-AUTO1 build. Run on HQ-AUTO1, elevated, after step 3 and step 4 (+ restart).
    Before running: create the agent pool 'HQ-OnPrem' in Azure DevOps (see README.md).
#>
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$OrgUrl         = 'https://dev.azure.com/CABIADS',
    [string]$Pool           = 'HQ-OnPrem',
    [string]$AgentName      = $env:COMPUTERNAME,
    [string]$GmsaName       = 'gMSA-ADOAgent',
    [string]$AgentDir       = 'D:\agent',
    [string]$OutputDir      = 'D:\ScriptOutput',
    [string]$ScriptsDir     = 'D:\Scripts',
    [string]$AgentVersion,                         # blank = latest release
    [switch]$Reconfigure
)
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$ServiceAccount = "$env:USERDOMAIN\$GmsaName`$"

# ------------------------------------------------------------------ 1. gMSA
Write-Host '>> gMSA' -ForegroundColor Cyan
Import-Module ActiveDirectory
try { Install-ADServiceAccount -Identity $GmsaName } catch { Write-Warning "Install-ADServiceAccount: $($_.Exception.Message)" }
if (-not (Test-ADServiceAccount -Identity $GmsaName)) {
    throw "This server cannot use $ServiceAccount. Check step 4 ran, then restart this server (or run: klist -li 0x3e7 purge) and try again."
}
Write-Host "   $ServiceAccount is usable on this server" -ForegroundColor Green

# ------------------------------------------------------------------ 2. Download agent
$configured = Test-Path (Join-Path $AgentDir '.agent')
if ($configured -and -not $Reconfigure) {
    Write-Host ">> Agent already configured in $AgentDir - use -Reconfigure to re-register." -ForegroundColor Yellow
} else {
    if ($configured -and $Reconfigure) {
        Write-Host '>> Removing existing agent registration' -ForegroundColor Cyan
        $pat0 = Read-Host -AsSecureString 'PAT (Agent Pools: Read & manage) to remove the existing agent'
        $plain0 = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($pat0))
        & (Join-Path $AgentDir 'config.cmd') remove --unattended --auth pat --token $plain0
        $plain0 = $null
    }

    Write-Host '>> Downloading agent' -ForegroundColor Cyan
    if (-not $AgentVersion) {
        $AgentVersion = (Invoke-RestMethod -Uri 'https://api.github.com/repos/microsoft/azure-pipelines-agent/releases/latest' -UseBasicParsing).tag_name.TrimStart('v')
    }
    $zipName = "vsts-agent-win-x64-$AgentVersion.zip"
    $zipPath = Join-Path $env:TEMP $zipName
    Invoke-WebRequest -Uri "https://download.agent.dev.azure.com/agent/$AgentVersion/$zipName" -OutFile $zipPath -UseBasicParsing
    New-Item -ItemType Directory -Path $AgentDir -Force | Out-Null
    Expand-Archive -Path $zipPath -DestinationPath $AgentDir -Force
    Write-Host "   agent $AgentVersion unpacked to $AgentDir" -ForegroundColor Green

    # -------------------------------------------------------------- 3. Register
    Write-Host '>> Registering agent' -ForegroundColor Cyan
    Write-Host "   Org: $OrgUrl   Pool: $Pool   Agent: $AgentName   Runs as: $ServiceAccount"
    $pat   = Read-Host -AsSecureString 'Paste the PAT (scope: Agent Pools - Read & manage)'
    $bstr  = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($pat)
    $plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr)
    try {
        Push-Location $AgentDir
        & .\config.cmd --unattended `
            --url $OrgUrl --auth pat --token $plain `
            --pool $Pool --agent $AgentName --replace `
            --work '_work' `
            --runAsService --windowsLogonAccount $ServiceAccount
        if ($LASTEXITCODE -ne 0) { throw "config.cmd exited with code $LASTEXITCODE" }
    } finally {
        Pop-Location
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        $plain = $null
    }
}

# ------------------------------------------------------------------ 4. Permissions + check
Write-Host '>> Folder permissions' -ForegroundColor Cyan
New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null
& icacls.exe $OutputDir /grant "${ServiceAccount}:(OI)(CI)M" /Q | Out-Null
Write-Host "   $ServiceAccount can write to $OutputDir" -ForegroundColor Green
if (Test-Path $ScriptsDir) {
    & icacls.exe $ScriptsDir /grant "${ServiceAccount}:(OI)(CI)RX" /Q | Out-Null
    Write-Host "   $ServiceAccount can read (not change) $ScriptsDir" -ForegroundColor Green
}

$svc = Get-CimInstance Win32_Service -Filter "Name LIKE 'vstsagent%'" | Select-Object -First 1
if (-not $svc) { throw 'Agent service not found.' }
if ($svc.State -ne 'Running') { Start-Service -Name $svc.Name; Start-Sleep 5; $svc = Get-CimInstance Win32_Service -Filter "Name='$($svc.Name)'" }
Write-Host ''
Write-Host ("Service : {0}`nState   : {1}`nRuns as : {2}" -f $svc.Name, $svc.State, $svc.StartName) -ForegroundColor Green
Write-Host ''
Write-Host 'NEXT:' -ForegroundColor Cyan
Write-Host "  1. In Azure DevOps: Organization settings > Agent pools > $Pool > Agents - $AgentName should show Online."
Write-Host '  2. REVOKE the PAT you used: User settings > Personal access tokens.'
Write-Host '  3. Run the test pipeline (pipelines\test-agent.yml in the repo).'
